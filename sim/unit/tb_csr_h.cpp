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
// Exercises V=0 M/HS/U accesses and V=1 VS/VU entry, CSR substitution,
// virtual-instruction exceptions, delegated trap state and virtual time.
// This is the implemented CSR/mode/timer surface, not full H instruction,
// G-stage permission, or core virtual timer interrupt acceptance.
//
// --------------------------------------------------------------- what it does
//
//   reset      each H/VS CSR resets to its table value (VSXL/UXL = 2)
//   m-mode     every H/VS CSR is readable and (where writable) writable from M
//   warl       hedeleg/hideleg/hstatus/hvip/hie/hcounteren/vs* round-trip their
//              legal set; the read-only fields do not move
//   translation hgatp/vsatp WARL modes match the implemented translation modes
//   time        guest time adds all 64 htimedelta bits modulo 2^64; host time
//              remains unchanged and counter access gates still apply
//   vs-timer    full64 offset-time compare, M/H enable hierarchy, HS/VS/VU/U
//              access and refused-write preservation, separate alias banks,
//              read-only automatic/manual pending OR, and write-edge arming
//   alias      hip.VSSIP is the writable alias of hvip.VSSIP; VSTIP/VSEIP are
//              read-only views; SGEIP is read-only zero
//   vs-alias   vsip/vsie are hideleg-gated views of hvip/hie: a write through a
//              view changes only the bits it exposes as writable aliases and
//              preserves the read-only pending/enable bits; a V=1 sip write is
//              the same alias
//   absent     the H CSRs this block does not implement (hcontext and custom
//              bands) raise illegal instruction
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

mosaic::Reporter* g_reporter = nullptr;

struct Failure {
  std::string what;
};

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw Failure{where + ": " + detail};
}

void Require(bool condition, const std::string& where, const std::string& detail) {
  if (!condition) Fail(where, detail);
  if (g_reporter != nullptr) g_reporter->Check(true, where);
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
  kScounteren = 0x106,
  kSip      = 0x144,
  kStvec    = 0x105,
  kSepc     = 0x141,
  kScause   = 0x142,
  kStval    = 0x143,
  kSatp     = 0x180,
  kMstatus  = 0x300,
  kMcause   = 0x342,
  kMtval    = 0x343,
  kMedeleg  = 0x302,
  kMideleg  = 0x303,
  kMtvec    = 0x305,
  kMtinst   = 0x34A,
  kMtval2   = 0x34B,
  kMcounteren = 0x306,
  kHstatus  = 0x600,
  kHedeleg  = 0x602,
  kHideleg  = 0x603,
  kHie      = 0x604,
  kHtimedelta = 0x605,
  kHcounteren = 0x606,
  kHgeie    = 0x607,
  kHtval    = 0x643,
  kHip      = 0x644,
  kHvip     = 0x645,
  kHtinst   = 0x64A,
  kHgatp    = 0x680,
  kHgeip    = 0xE12,
  kTime     = 0xc01,
  kMenvcfg = 0x30A,
  kHenvcfg = 0x60A,
  kStimecmp = 0x14D,
  kVstimecmp = 0x24D,
  // Addresses this block deliberately leaves unimplemented.
  kAbsentHcontext = 0x6A8,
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
constexpr uint64_t kMstatusTVM = 0x0000'0000'0010'0000ull;  // bit 20

// Ssstateen field positions (smstateen.adoc State Enable 0 figures): bit 62 is
// ENVCFG, which mstateen0 uses to gate senvcfg, and bit 63 is SE0, which gates
// the matching sstateen/hstateen CSRs (and is the general "bit 63" of mstateen0).
constexpr uint64_t kStateenEnvcfg = 0x4000'0000'0000'0000ull;  // bit 62
constexpr uint64_t kStateenBit63  = 0x8000'0000'0000'0000ull;  // bit 63 (SE0 in stateen0)
// Guest-page-fault causes (Priv Table mcause): 20 instruction, 21 load, 22
// store/AMO. An implicit VS-stage access that faults is reported as a load
// guest-page fault with the pseudoinstruction below in mtinst/htinst.
constexpr uint64_t kCauseInstrGuestPageFault = 20;
constexpr uint64_t kCauseLoadGuestPageFault = 21;
// The RV64 read pseudoinstruction an implicit memory read must record
// (src/hypervisor.tex htest-encodings): bits [1:0] = 00, [6:2] = 0, bit 12 set.
constexpr uint64_t kHtinstImplicitRead = UINT64_C(0x3000);
// An interrupt cause: mcause bit 63 set with the code in the low bits. VSTI is
// the virtual supervisor timer interrupt (code 6); translated for a VS delivery
// it becomes STI (code 5).
constexpr uint64_t kCauseVsti = (UINT64_C(1) << 63) | 6;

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
  uint64_t htval = 0;   // faulting GPA>>2 for a guest-page fault
  uint64_t htinst = 0;  // transformed trapping instruction for htinst
  bool     gva = false; // the faulting explicit access was HLV/HLVX/HSV
  bool mret = false;
  bool sret = false;
  bool fp_dirty = false;
  bool vec_dirty = false;
};

struct Obs {
  uint64_t rdata = 0;
  bool illegal = false;
  bool wr_illegal = false;
  uint8_t priv = kPrivM;
  uint8_t v = 0;                 // the virtualization mode V
  bool virtual_insn = false;     // cause 22 rather than cause 2
  uint64_t mstatus = 0;
  uint64_t hstatus = 0;
  uint64_t vsstatus = 0;
  uint64_t vsatp = 0;
  uint64_t hgatp = 0;
  uint64_t vstvec = 0;
  uint64_t htval = 0;
  uint64_t trap_target = 0;
  bool mret_commit = false;
  bool sret_commit = false;
  uint64_t hip = 0;
  bool irq_imminent = false;
  bool stip = false;
};

class Harness {
 public:
  Harness(Vmosaic_csr_tb* dut, mosaic::ClockDriver* clk, uint64_t max_cycles)
      : dut_(dut), clk_(clk), max_cycles_(max_cycles) {}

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
      o.v = dut_->o_v_o ? 1 : 0;
      o.virtual_insn = dut_->o_virtual_insn_o != 0;
      o.mstatus = dut_->o_mstatus_o;
      o.hstatus = dut_->o_hstatus_o;
      o.vsstatus = dut_->o_vsstatus_o;
      o.vsatp = dut_->o_vsatp_o;
      o.hgatp = dut_->o_hgatp_o;
      o.vstvec = dut_->o_vstvec_o;
      o.htval = dut_->o_htval_o;
      o.trap_target = dut_->trap_target_o;
      o.hip = dut_->o_hip_o;
      o.irq_imminent = dut_->o_irq_imminent_o != 0;
      o.stip = dut_->o_stimecmp_pending_o != 0;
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

  // csrrs addr, rs1: set the bits of `value`, leaving every other bit alone.
  Obs Set(uint16_t addr, uint64_t value) {
    Stim s;
    s.addr = addr;
    s.we = true;
    s.op = 2;  // mosaic_pkg::CSR_RS
    s.wdata = value;
    return Cycle(s);
  }

  // csrrc addr, rs1: clear the bits of `value`, leaving every other bit alone.
  Obs Clear(uint16_t addr, uint64_t value) {
    Stim s;
    s.addr = addr;
    s.we = true;
    s.op = 3;  // mosaic_pkg::CSR_RC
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

  // A read that must raise a *virtual* instruction exception: refused by the
  // CSR privilege or counter gate, but HS-qualified, so in V=1 the core turns
  // cause 2 into cause 22 (src/hypervisor.tex L2854-L2872).
  Obs ReadVirtual(uint16_t addr, const std::string& where) {
    const Obs o = Read(addr);
    Require(o.illegal, where,
            "CSR " + Hex(addr) + " was accepted in V=1 but must be refused");
    Require(o.virtual_insn, where,
            "CSR " + Hex(addr) + " raised illegal instruction in V=1 but must raise "
            "a virtual instruction (it is HS-qualified)");
    return o;
  }

  // A read that must raise a plain illegal instruction even in V=1: not
  // HS-qualified, so the virtual-instruction substitution does not apply.
  Obs ReadPlainIllegal(uint16_t addr, const std::string& where) {
    const Obs o = Read(addr);
    Require(o.illegal, where,
            "CSR " + Hex(addr) + " was accepted in V=1 but must be refused");
    if (o.virtual_insn) {
      Fail(where, "CSR " + Hex(addr) + " raised a virtual instruction but is not "
                  "HS-qualified (an M-mode CSR must stay an illegal instruction)");
    }
    return o;
  }

  // HS -> VS with an SRET whose hstatus.SPV=1 and sstatus.SPP=1 (Table h-spp).
  // The hart must already be in HS.
  void SretToVs(const std::string& where) {
    const Obs armed = Write(kHstatus, 0x80); // SPV=1
    Require(!armed.wr_illegal, where + "/hs-hstatus-write",
            "HS must be able to arm guest entry through hstatus");
    Write(kSstatus, 0x100);       // SPP=1
    Sret(where);
    const Obs o = Read(kMstatus);
    Require(o.v == 1 && o.priv == kPrivS, where,
            "SRET with SPV=1/SPP=1 did not enter VS-mode (v=" + Dec(o.v) +
                " priv=" + Dec(o.priv) + ")");
  }

  // M -> HS with MRET, then HS -> VS. Leaves the hart in VS-mode, V=1.
  void EnterVs(const std::string& where) {
    EnterMode(kPrivS, 0, where);
    SretToVs(where);
  }

  // M -> HS -> VU: SPV=1, sstatus.SPP=0.
  void EnterVu(const std::string& where) {
    EnterMode(kPrivS, 0, where);
    Write(kHstatus, 0x80);        // SPV=1
    Write(kSstatus, 0x0);         // SPP=0
    Sret(where);
    const Obs o = Read(kMstatus);
    Require(o.v == 1 && o.priv == kPrivU, where,
            "SRET with SPV=1/SPP=0 did not enter VU-mode (v=" + Dec(o.v) +
                " priv=" + Dec(o.priv) + ")");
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
  void TrapToM(const std::string& where, uint64_t cause = 2) {
    Stim s;
    s.trap = true;
    s.cause = cause;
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
    dut_->fp_fs_dirty_i = s.fp_dirty ? 1 : 0;
    dut_->vec_vs_dirty_i = s.vec_dirty ? 1 : 0;
    dut_->trap_valid_i = s.trap ? 1 : 0;
    dut_->trap_cause_i = s.cause;
    dut_->trap_tval_i = s.tval;
    dut_->trap_epc_i = s.epc;
    dut_->trap_htval_i = s.htval;
    dut_->trap_htinst_i = s.htinst;
    dut_->trap_gva_i = s.gva ? 1 : 0;
    dut_->mret_valid_i = s.mret ? 1 : 0;
    dut_->sret_valid_i = s.sret ? 1 : 0;
    dut_->mip_i = s.mip;
    dut_->mtime_i = s.mtime;
    dut_->pmp_rdata_i = s.pmp;
  }

  Vmosaic_csr_tb* dut_;
  mosaic::ClockDriver* clk_;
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
  h->ExpectValue(kHtimedelta, 0, where, "htimedelta resets to 0");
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
      kHstatus, kHedeleg, kHideleg, kHie, kHtimedelta, kHcounteren, kHgeie,
      kHtval, kHip, kHvip, kHtinst, kHgeip, kHgatp,
      kVsstatus, kVsie, kVsip, kVstvec, kVsscratch, kVsepc, kVscause, kVstval, kVsatp,
  };
  for (uint16_t addr : readable) {
    h->ReadOk(addr, where);
  }
  // ... and the addresses this block leaves out raise illegal instruction, even
  // from M-mode: they are not implemented at all.
  const uint16_t absent[] = {
      kAbsentUnallocH, kAbsentHcontext, kAbsentCustomH,
      kAbsentMstateen0h, kAbsentHstateen0h, kAbsentSstateen4,
  };
  for (uint16_t addr : absent) {
    h->ReadIllegal(addr, where);
  }
}

void PhaseTimeOffset(Harness* h) {
  const std::string where = "time-offset";
  const auto expect_time = [&](uint64_t actual, uint64_t expected, const char* mode) {
    Stim s;
    s.addr = kTime;
    s.mtime = actual;
    const Obs o = h->Cycle(s);
    Require(!o.illegal, where, std::string(mode) + " time read was refused");
    Require(o.rdata == expected, where,
            std::string(mode) + " time offset: got " + Hex(o.rdata) +
                " expected " + Hex(expected));
  };
  // Full-width, positive, negative, and wraparound offsets; unsigned addition
  // is the ISA's modulo-2^64 operation, independent of the DUT implementation.
  const uint64_t offsets[] = {UINT64_C(0x8123456789abcdef), 37, UINT64_MAX - 41};
  const uint64_t times[] = {0, 101, UINT64_MAX - 13};
  for (uint64_t delta : offsets) {
    h->Write(kMcounteren, 2);
    h->Write(kHcounteren, 2);
    h->Write(kScounteren, 2);
    h->ExpectWrite(kHtimedelta, delta, UINT64_MAX, 0, where, "full-width time offset");
    for (uint64_t time : times) expect_time(time, time, "M");
    h->EnterMode(kPrivS, 0, where);
    for (uint64_t time : times) expect_time(time, time, "HS");
    h->TrapToM(where);
    h->EnterMode(kPrivU, 0, where);
    for (uint64_t time : times) expect_time(time, time, "U");
    h->TrapToM(where);
    h->EnterVs(where);
    for (uint64_t time : times) expect_time(time, time + delta, "VS");
    const Obs denied_read = h->ReadIllegal(kHtimedelta, where);
    Require(denied_read.virtual_insn, where,
            "VS htimedelta access must raise virtual instruction");
    const Obs denied_write = h->Write(kHtimedelta, 0);
    Require(denied_write.wr_illegal && denied_write.virtual_insn, where,
            "VS must not overwrite the host time offset");
    h->TrapToM(where);
    h->ExpectValue(kHtimedelta, delta, where, "refused guest write preserves time offset");
    h->EnterVu(where);
    for (uint64_t time : times) expect_time(time, time + delta, "VU");
    h->TrapToM(where);
  }
  // Offset storage does not bypass counter permissions or alter exception type.
  h->Write(kHcounteren, 0);
  h->EnterVs(where);
  Require(h->ReadIllegal(kTime, where).virtual_insn, where,
          "hcounteren.TM=0 must virtual-trap guest time");
  h->TrapToM(where);
  h->Write(kHcounteren, 2);
  h->Write(kMcounteren, 0);
  h->EnterVs(where);
  Require(!h->ReadIllegal(kTime, where).virtual_insn, where,
          "mcounteren.TM=0 must illegal-trap guest time");
  h->TrapToM(where);
  h->Write(kMcounteren, 2);
  h->Write(kScounteren, 0);
  h->EnterVu(where);
  h->ReadIllegal(kTime, where);
  h->TrapToM(where);
}

void PhaseHstatus(Harness* h) {
  const std::string where = "hstatus";
  const uint64_t reset = 0x0000'0002'0000'0000ull;
  const uint64_t mask = 0x0000'0000'0070'03c0ull;  // VTSR/VTW/VTVM/HU/SPVP/SPV/GVA
  // The writable set is written explicitly rather than as all-ones: the
  // architecture fixes VTSR/VTW/VTVM/HU/SPVP/SPV/GVA as writable and
  // VSXL/VGEIN/VSBE as read-only, and any further writable field (Ssnpm's
  // HUPMM) must not have to be enumerated here to keep this check honest.
  h->ExpectWrite(kHstatus, mask, mask, reset, where,
                 "hstatus VTSR/VTW/VTVM/HU/SPVP/SPV/GVA round-trip");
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
  // mideleg: the three VS-level interrupt bits are read-only one with H
  // ("When the hypervisor extension is implemented, bits 10, 6, and 2 of
  // mideleg ... are each read-only one", src/hypervisor.tex L2263-L2268). The
  // other writable bits still move.
  h->ExpectValue(kMideleg, UINT64_C(0x444), where,
                 "mideleg bits 2/6/10 are read-only one with H");
  h->Write(kMideleg, 0);
  h->ExpectValue(kMideleg, UINT64_C(0x444), where,
                 "a mideleg write cannot clear the read-only-one bits");
  h->Write(kMideleg, UINT64_C(0x22));
  h->ExpectValue(kMideleg, UINT64_C(0x466), where,
                 "mideleg keeps its writable bits alongside the read-only ones");
  h->Write(kMideleg, 0);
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
#ifdef MOSAIC_HCSR_MUTANT_HGATP_EXPECT_BARE
  // NEGATIVE CONTROL (driver side, CASE=hypervisor.csr_block): the checker
  // expects the pre-Shgatpa *Bare-only* hgatp, so on the correct DUT it fails
  // with the hgatp check's name. This is the mirror of
  // MOSAIC_CSR_MUTANT_HGATP_MODES and it proves the mode-parity check can fail
  // -- i.e. that a regression back to Bare-only hgatp would be caught. The
  // control had to be retargeted when Shgatpa landed: before, the defect was
  // "accepts a writable hgatp", which is now the *required* behaviour, so a
  // driver that expected a writable register agreed with the DUT by
  // construction and produced an identical binary.
  h->Write(kHgatp, UINT64_C(0x8abc'1234'5678'9abc));
  h->ExpectValue(kHgatp, 0, where,
                 "hgatp is Bare-only, so Sv39x4 must not read back");
  return;
#endif
  // ---------------------------------------------------------------- Shgatpa
  // hgatp supports Bare and Sv39x4 -- the G-stage counterpart of every mode
  // satp implements (Bare and Sv39 here), plus Bare. A supported mode round-
  // trips with the PPN; the 16 KiB root rule makes PPN[1:0] read-only zero
  // (src/hypervisor.tex L1256-L1262) and VMIDLEN=0 leaves VMID and bits 59:58
  // read-only zero. An unsupported MODE is WARL and must not read back as a
  // mode the machine cannot execute: it canonicalises to Bare (L1250-L1252).
  h->Write(kHgatp, UINT64_C(0x8abc'1234'5678'9abc));
  // Written 0x8abc'1234'5678'9abc: MODE=8, VMID (57:44) and 59:58 read-only
  // zero, PPN[43:2] = 0x2345678_9abc, PPN[1:0] read-only zero.
  h->ExpectValue(kHgatp, UINT64_C(0x8000'0234'5678'9abc), where,
                 "hgatp holds Sv39x4 with PPN[43:2] and reads VMID/PPN[1:0] as zero");
  Require((h->ReadOk(kHgatp, where) & 0x3) == 0, where,
          "hgatp PPN[1:0] must be read-only zero for the 16 KiB root");
  h->Write(kHgatp, UINT64_C(0x9abc'0000'0000'0000));
  Require((h->ReadOk(kHgatp, where) >> 60) == 0, where,
          "an unsupported hgatp MODE (Sv48x4) must canonicalise to Bare");
  h->Write(kHgatp, ~UINT64_C(0));
  Require((h->ReadOk(kHgatp, where) >> 60) == 0, where,
          "an unsupported hgatp MODE (15) must canonicalise to Bare");
  h->Write(kHgatp, 0);
  h->ExpectValue(kHgatp, 0, where, "hgatp is Bare after a Bare write");
  // ---------------------------------------------------------------- Shvsatpa
  // vsatp supports every mode satp does (Bare and Sv39), with ASID/PPN storage.
  // An unsupported MODE canonicalises to Bare (src/hypervisor.tex L1821-L1823).
  h->Write(kVsatp, UINT64_C(0x8abc'1234'5678'9abc));
  h->ExpectValue(kVsatp, UINT64_C(0x8abc'1234'5678'9abc), where,
                 "vsatp holds Sv39 with ASID and PPN");
  h->Write(kVsatp, UINT64_C(0x9abc'0000'0000'0000));
  Require((h->ReadOk(kVsatp, where) >> 60) == 0, where,
          "an unsupported vsatp MODE (Sv48) must canonicalise to Bare");
  const uint64_t got = h->ReadOk(kVsatp, where);
  Require((got >> 60) == 0, where, "vsatp.MODE read back non-Bare (" + Hex(got >> 60) + ")");
  h->Write(kVsatp, 0);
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
  const Obs vs_write = h->Write(kVsstatus, ~UINT64_C(0));
  Require(!vs_write.wr_illegal, where, "HS must be able to write vsstatus");
  const uint64_t vs = h->ReadOk(kVsstatus, where);
  Require((vs >> 32 & 0x3) == 2, where, "vsstatus.UXL is not read-only 2");
  // vsie and vsip are *views* of hie and hip, not storage (src/hypervisor.tex
  // L1585-L1598): while the matching hideleg bit is zero the VS bits are
  // read-only zeros, and while it is set they alias hie/hip. So a write with
  // hideleg clear changes nothing, and one with hideleg set lands in hie/hip.
  h->ExpectWrite(kVsie, ~UINT64_C(0), 0, 0, where,
                 "vsie is read-only zero while hideleg is clear");
  h->ExpectWrite(kVsip, ~UINT64_C(0), 0, 0, where,
                 "vsip is read-only zero while hideleg is clear");
  // The gate has to hold in the other direction too: a write through a closed
  // alias must leave the aliased register alone. Seeding hie/hvip and then
  // writing all-ones through vsie/vsip must not clear the VS pending/enable
  // bits the view cannot name.
  h->Write(kHie, UINT64_C(0x444));
  h->Write(kHvip, UINT64_C(0x4));
  h->Write(kVsie, 0);
  h->Write(kVsip, 0);
  h->ExpectValue(kHie, UINT64_C(0x444), where,
                 "a vsie write must not touch hie while hideleg is clear");
  h->ExpectValue(kHvip, UINT64_C(0x4), where,
                 "a vsip write must not touch hvip while hideleg is clear");
  h->Write(kHie, 0);
  h->Write(kHvip, 0);
  h->Write(kHideleg, UINT64_C(0x444));
  h->ExpectWrite(kVsie, ~UINT64_C(0), 0x222ull, 0, where,
                 "vsie aliases hie.VSEIE/VSTIE/VSSIE when hideleg is set");
  h->ExpectValue(kHie, UINT64_C(0x444), where, "a vsie write lands in hie");
  // vsip.SEIP aliases the read-only hip.VSEIP, so a write of hvip.VSEIP is
  // observable through vsip, and a vsip write must leave it alone. This is the
  // preservation rule: the view may change only the bits it exposes as
  // writable, so a vsip.SSIP write must not drop hvip.VSEIP.
  h->Write(kHvip, UINT64_C(0x400));
  h->ExpectValue(kVsip, UINT64_C(0x200), where, "vsip.SEIP aliases hip.VSEIP");
  h->Write(kVsip, UINT64_C(0x202));          // vsip.SEIP | vsip.SSIP
  h->ExpectValue(kHvip, UINT64_C(0x404), where,
                 "a vsip.SSIP write must preserve hvip.VSEIP");
  h->ExpectValue(kVsip, UINT64_C(0x202), where,
                 "vsip.SEIP|SSIP reads back after a vsip write");
  // vsip.SEIP is read-only (it aliases the read-only hip.VSEIP), so setting or
  // clearing that one bit must leave hvip alone -- unlike a full csrw vsip,
  // which also writes the writable vsip.SSIP.
  h->Set(kVsip, UINT64_C(0x200));            // csrrs vsip.SEIP
  h->ExpectValue(kHvip, UINT64_C(0x404), where,
                 "csrrs vsip.SEIP is read-only and must not touch hvip.VSEIP");
  h->Clear(kVsip, UINT64_C(0x200));          // csrrc vsip.SEIP
  h->ExpectValue(kHvip, UINT64_C(0x404), where,
                 "csrrc vsip.SEIP is read-only and must not touch hvip.VSEIP");
  // csrrs/csrrc move only vsip.SSIP, and neither touches the pending VSEIP:
  // set adds VSSIP, clear removes VSSIP, hvip.VSEIP survives both.
  h->Write(kHvip, UINT64_C(0x400));
  h->Set(kVsip, UINT64_C(0x2));              // csrrs vsip, 2
  h->ExpectValue(kHvip, UINT64_C(0x404), where,
                 "csrrs vsip.SSIP sets hvip.VSSIP and preserves hvip.VSEIP");
  h->Clear(kVsip, UINT64_C(0x2));            // csrrc vsip, 2
  h->ExpectValue(kHvip, UINT64_C(0x400), where,
                 "csrrc vsip.SSIP clears hvip.VSSIP and preserves hvip.VSEIP");
  h->ExpectValue(kVsip, UINT64_C(0x200), where,
                 "vsip reads only hvip.VSEIP after the SSIP clear");
  // The same preservation through vsie: setting one VS enable with csrrs must
  // not clear the other two, and clearing one with csrrc must not clear them.
  h->Write(kHie, 0);
  h->Set(kVsie, UINT64_C(0x2));              // vsie.SSIE -> hie.VSSIE
  h->ExpectValue(kHie, UINT64_C(0x4), where, "csrrs vsie.SSIE sets hie.VSSIE");
  h->Set(kVsie, UINT64_C(0x200));            // vsie.SEIE -> hie.VSEIE
  h->ExpectValue(kHie, UINT64_C(0x404), where,
                 "csrrs vsie.SEIE adds hie.VSEIE and preserves hie.VSSIE");
  h->Clear(kVsie, UINT64_C(0x2));            // clear only VSSIE
  h->ExpectValue(kHie, UINT64_C(0x400), where,
                 "csrrc vsie.SSIE clears hie.VSSIE and preserves hie.VSEIE");
  // Leave the block as the next phase expects to find it.
  h->Write(kHvip, 0);
  h->Write(kHie, 0);
  h->Write(kHideleg, 0);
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
  h->ExpectWrite(kHtimedelta, UINT64_C(0x8123456789abcdef), UINT64_MAX, 0,
                 where, "HS-mode can write all htimedelta bits");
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
  h->ReadIllegal(kHtimedelta, where);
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


// ---------------------------------------------------------------------------
// M53: the virtualization mode V, the VS/VU transitions, the V=1 CSR
// substitution, the virtual-instruction exception, and trap delivery to HS/VS.
// ---------------------------------------------------------------------------

// Field positions from the RV64 figures: hstatus SPV=7, SPVP=8, GVA=6
// (src/hypervisor.tex L196-L232); mstatus MPV=39, GVA=38 (L2175-L2188);
// sstatus/vsstatus SPP=8.
constexpr uint64_t kHstatusSPV  = 0x80ull;
constexpr uint64_t kHstatusSPVP = 0x100ull;
constexpr uint64_t kHstatusGVA  = 0x40ull;
constexpr uint64_t kMstatusMPV  = 0x0000'0080'0000'0000ull;
constexpr uint64_t kMstatusGVA  = 0x0000'0040'0000'0000ull;
constexpr uint64_t kSstatusSPP  = 0x100ull;

void PhaseVModeSret(Harness* h) {
  const std::string where = "v-mode-sret";
  // The SRET path: "When an SRET instruction is executed when V=0, V is set to
  // SPV" and the new mode is (SPV, SPP) per Table h-spp. Note that `SPV` is a
  // field of hstatus and `SPP` of sstatus, both writable from HS.
  h->EnterVs(where);
  // The hart is in VS now; hstatus must show SPV and sstatus.SPP.
  Require((h->Read(kMstatus).hstatus & kHstatusSPV) == 0, where,
          "hstatus.SPV must be cleared by the SRET that entered VS");
  // An SRET *in* VS keeps V=1 and returns to VS or VU from vsstatus.SPP.
  h->Write(kSstatus, kSstatusSPP);   // lands in vsstatus.SPP (V=1 substitution)
  h->Sret(where);
  Obs o = h->Read(kMstatus);
  Require(o.v == 1 && o.priv == kPrivS, where,
          "an SRET in VS with SPP=1 must stay VS (v=" + Dec(o.v) + " priv=" + Dec(o.priv) + ")");
  h->Write(kSstatus, 0);             // vsstatus.SPP = 0 -> VU
  h->Sret(where);
  o = h->Read(kMstatus);
  Require(o.v == 1 && o.priv == kPrivU, where,
          "an SRET in VS with SPP=0 must enter VU (v=" + Dec(o.v) + " priv=" + Dec(o.priv) + ")");
  // Back to M for the next phase: a trap with medeleg clear and V=1 goes to M.
  h->TrapToM(where);
}

void PhaseVModeMret(Harness* h) {
  const std::string where = "v-mode-mret";
  // The MRET path: V <- MPV unless MPP=3. MPP=1 gives VS, MPP=0 gives VU.
  h->Write(kMstatus, kMstatusMPV | (uint64_t(kPrivS) << 11));
  h->Mret(where);
  Obs o = h->Read(kMstatus);
  Require(o.v == 1 && o.priv == kPrivS, where,
          "MRET with MPV=1,MPP=S must enter VS (v=" + Dec(o.v) + " priv=" + Dec(o.priv) + ")");
  // "MRET then in mstatus sets MPV=0, MPP=0, MIE=MPIE, and MPIE=1"
  // (src/hypervisor.tex L3546-L3551).
  Require((o.mstatus & kMstatusMPV) == 0, where,
          "MRET must clear mstatus.MPV");
  // A trap out of VS into M records MPV=1 (the V it came from).
  h->TrapToM(where);
  Require((h->Read(kMstatus).mstatus & kMstatusMPV) != 0, where,
          "a trap taken from VS into M must set mstatus.MPV");
  h->Write(kMstatus, kMstatusMPV | (uint64_t(kPrivU) << 11));
  h->Mret(where);
  o = h->Read(kMstatus);
  Require(o.v == 1 && o.priv == kPrivU, where,
          "MRET with MPV=1,MPP=U must enter VU (v=" + Dec(o.v) + " priv=" + Dec(o.priv) + ")");
  // MPP=3 ignores MPV: V must remain 0.
  h->TrapToM(where);
  h->Write(kMstatus, kMstatusMPV | (uint64_t(kPrivM) << 11));
  h->Mret(where);
  o = h->Read(kMstatus);
  Require(o.v == 0 && o.priv == kPrivM, where,
          "MRET with MPP=3 must ignore MPV and stay V=0 (v=" + Dec(o.v) + ")");
}

void PhaseVSubstitution(Harness* h) {
  const std::string where = "v-substitution";
  h->EnterVs(where);
  // "When V=1, the VS CSRs substitute for the corresponding supervisor CSRs
  // ... Instructions that normally read or modify a supervisor CSR shall
  // instead access the corresponding VS CSR" (src/hypervisor.tex L109-L113).
  // First seed vsstatus/vsatp from HS (they are ordinary storage at V=0), then
  // re-enter and see the same values through the supervisor addresses.
  h->TrapToM(where);
  h->EnterMode(kPrivS, 0, where);
  h->Write(kVsstatus, UINT64_C(0x40000));   // SUM (bit 18), inside the sstatus view
  h->Write(kVsatp, UINT64_C(0x8abc'1234'5678'9abc));
  // Enter VS from HS without going through M again: SRET with SPV=1.
  h->Write(kHstatus, kHstatusSPV);
  h->Write(kSstatus, kSstatusSPP);
  h->Sret(where);
  const Obs o = h->Read(kMstatus);
  Require(o.v == 1 && o.priv == kPrivS, where, "did not re-enter VS");
  // sstatus now reads vsstatus (masked to the sstatus view), satp reads vsatp.
  const uint64_t ss = h->ReadOk(kSstatus, where);
  Require((ss & UINT64_C(0x40000)) != 0, where,
          "a V=1 read of sstatus must return vsstatus (read " + Hex(ss) + ")");
  const uint64_t satp = h->ReadOk(kSatp, where);
  Require(satp == UINT64_C(0x8abc'1234'5678'9abc), where,
          "a V=1 read of satp must return vsatp (read " + Hex(satp) + ")");
  // A V=1 write of satp lands in vsatp, not satp.
  h->Write(kSatp, UINT64_C(0x8011'2233'4455'6677));
  Require(h->Read(kMstatus).vsatp == UINT64_C(0x8011'2233'4455'6677), where,
          "a V=1 write of satp did not land in vsatp");
  // And scause/stval/vsepc substitute too.
  h->Write(kStval, UINT64_C(0xfeed));
  h->TrapToM(where);
  h->EnterMode(kPrivS, 0, where);
  Require(h->ReadOk(kVstval, where) == UINT64_C(0xfeed), where,
          "a V=1 write of stval did not land in vstval");
}

void PhaseSipAliasV(Harness* h) {
  const std::string where = "v-sip-alias";
  // The V=1 substitution of sip is the vsip alias (src/hypervisor.tex
  // L109-L113, L1585-L1598): a V=1 sip write must land in hvip.VSSIP and must
  // not drop the read-only pending hvip.VSEIP. The H state is seeded from HS
  // (hvip is not accessible from VS), then the write goes through the
  // supervisor address and the result is inspected back in HS.
  h->EnterMode(kPrivS, 0, where);            // M -> HS (V=0)
  h->Write(kHideleg, UINT64_C(0x444));       // expose the VS aliases
  h->Write(kHvip, UINT64_C(0x400));          // VSEIP pending
  h->SretToVs(where);                        // HS -> VS (V=1)
  h->Write(kSip, UINT64_C(0x202));           // sip.SEIP | sip.SSIP, substituted
  h->ExpectValue(kSip, UINT64_C(0x202), where,
                 "a V=1 sip write must land in vsip");
  h->TrapToM(where);                         // back to M to read hvip
  h->EnterMode(kPrivS, 0, where);            // M -> HS
  h->ExpectValue(kHvip, UINT64_C(0x404), where,
                 "a V=1 sip.SSIP write lands in hvip.VSSIP and preserves hvip.VSEIP");
  // The set/clear forms through the same substitution move only VSSIP.
  h->Write(kHvip, UINT64_C(0x400));
  h->SretToVs(where);
  h->Set(kSip, UINT64_C(0x2));               // csrrs sip.SSIP in V=1
  h->ExpectValue(kSip, UINT64_C(0x202), where,
                 "csrrs sip.SSIP in V=1 sets vsip.SSIP");
  h->Clear(kSip, UINT64_C(0x2));             // csrrc sip.SSIP in V=1
  h->ExpectValue(kSip, UINT64_C(0x200), where,
                 "csrrc sip.SSIP in V=1 clears vsip.SSIP");
  h->TrapToM(where);
  h->EnterMode(kPrivS, 0, where);
  h->ExpectValue(kHvip, UINT64_C(0x400), where,
                 "csrrs/csrrc sip in V=1 leave hvip.VSEIP pending");
  // The gate through the substitution: with hideleg[2] clear, vsip.SSIP is
  // read-only zero, so a V=1 sip write cannot clear the pending hvip.VSSIP.
  h->Write(kHideleg, 0);
  h->Write(kHvip, UINT64_C(0x4));
  h->SretToVs(where);
  h->Write(kSip, 0);
  h->TrapToM(where);
  h->EnterMode(kPrivS, 0, where);
  h->ExpectValue(kHvip, UINT64_C(0x4), where,
                 "a V=1 sip write must not touch hvip while hideleg is clear");
  // Leave the block as the next phase expects to find it.
  h->Write(kHvip, 0);
  h->Write(kHideleg, 0);
}

void PhaseVirtualInstruction(Harness* h) {
  const std::string where = "v-virtual-insn";
  // "in VS-mode or VU-mode, attempts to access an implemented non-high-half
  // hypervisor CSR or VS CSR when the same access (read/write) would be allowed
  // in HS-mode" is a virtual instruction (src/hypervisor.tex L2918-L2924), as
  // is a VU-mode supervisor CSR access (L2934-L2938). An M-mode CSR is not
  // HS-qualified and stays an illegal instruction.
  h->EnterVs(where);
  h->ReadVirtual(kHstatus, where);
  h->ReadVirtual(kVsstatus, where);
  h->ReadVirtual(kVsatp, where);
  h->ReadVirtual(kHgatp, where);
  h->ReadPlainIllegal(kMstatus, where);
  h->ReadPlainIllegal(kMtvec, where);
  // The counter case: with mcounteren.CY set and hcounteren.CY clear, a VS read
  // of cycle is a virtual instruction; with hcounteren.CY set it is legal.
  h->TrapToM(where);
  h->Write(kMcounteren, UINT64_C(0x1));   // CY for a less-privileged mode
  h->Write(kHcounteren, UINT64_C(0x0));
  h->EnterVs(where);
  h->ReadVirtual(0xC00, where);           // cycle
  h->TrapToM(where);
  h->Write(kHcounteren, UINT64_C(0x1));
  h->EnterVs(where);
  Require(!h->Read(0xC00).illegal, where,
          "a VS read of cycle must be legal with mcounteren.CY and hcounteren.CY set");
  // VU is stricter: a supervisor CSR access is virtual even though VU is the
  // least-privileged mode.
  h->TrapToM(where);
  h->EnterVu(where);
  h->ReadVirtual(kSstatus, where);
  h->ReadVirtual(kHstatus, where);
  h->TrapToM(where);
}

void PhaseTrapToVs(Harness* h) {
  const std::string where = "v-trap-vs";
  // A trap from V=1 goes to M unless medeleg/mideleg delegate it to HS, and on
  // from HS to VS when hedeleg/hideleg do (src/hypervisor.tex L3040-L3044).
  h->Write(kMedeleg, UINT64_C(1) << 2);     // illegal instruction -> HS
  h->Write(kHedeleg, UINT64_C(1) << 2);     // and on to VS
  h->EnterMode(kPrivS, 0, where);
  h->Write(kVstvec, UINT64_C(0x8000'0000));
  h->SretToVs(where);
  Stim s;
  s.trap = true;
  s.cause = 2;                 // illegal instruction, delegated to VS
  s.tval = UINT64_C(0xdead);
  s.epc = UINT64_C(0x1110);   // vsepc bit 0 is read-only zero
  const Obs trap_o = h->Cycle(s);
  Obs o = h->Read(kMstatus);
  Require(o.v == 1 && o.priv == kPrivS, where,
          "a trap delegated to VS must stay V=1,VS (v=" + Dec(o.v) + ")");
  Require(trap_o.trap_target == UINT64_C(0x8000'0000), where,
          "a trap delegated to VS must vector through vstvec (target " +
              Hex(trap_o.trap_target) + ")");
  // Shvstvala: the trap wrote vsepc/vscause/vstval. To read them the hart must
  // leave VS, and a *guest-page fault* (21) is the one class that cannot be
  // delegated to VS (hedeleg carries no bit 21), so it takes the hart to M
  // without needing to write M-mode delegation registers while V=1 (which
  // would be refused).
  h->TrapToM(where, 21);
  Require(h->ReadOk(kVscause, where) == 2, where,
          "vscause was not written with the VS-mode trap cause");
  Require(h->ReadOk(kVstval, where) == UINT64_C(0xdead), where,
          "Shvstvala: vstval was not written with the VS-mode trap value");
  Require(h->ReadOk(kVsepc, where) == UINT64_C(0x1110), where,
          "vsepc was not written with the VS-mode trap PC");
}

void PhaseTrapToVsIrq(Harness* h) {
  const std::string where = "v-trap-vs-irq";
  // A virtual supervisor interrupt taken into VS-mode is translated: "a virtual
  // supervisor timer interrupt (6) is translated into a supervisor timer
  // interrupt (5) for VS-mode, including the value written to vscause on an
  // interrupt trap" (src/hypervisor.tex L456-L465). mideleg bits 2/6/10 are
  // read-only one, so the interrupt is delegated past M; hideleg[6] sends it on
  // to VS. hideleg is an HS-level register, so it is written before entering VS.
  h->Write(kHideleg, UINT64_C(1) << 6);
  h->EnterMode(kPrivS, 0, where);
  h->Write(kVstvec, UINT64_C(0x8000'0000));   // Direct
  h->SretToVs(where);
  Stim s;
  s.trap = true;
  s.cause = kCauseVsti;                        // interrupt bit 63 | code 6
  s.epc = UINT64_C(0x2220);
  const Obs trap_o = h->Cycle(s);
  Require(trap_o.trap_target == UINT64_C(0x8000'0000), where,
          "a VSTI delegated to VS must vector through vstvec (target " +
              Hex(trap_o.trap_target) + ")");
  // Leave VS to read vscause. A guest-page fault cannot be delegated to VS, so
  // it takes the hart to M without touching vscause.
  h->TrapToM(where, 21);
  Require(h->ReadOk(kVscause, where) == ((UINT64_C(1) << 63) | 5), where,
          "vscause must hold the translated VSTI cause (interrupt bit | 5), not the virtual 6 (read " +
              Hex(h->ReadOk(kVscause, where)) + ")");

  // A delegated virtual interrupt from VU raises privilege to VS, but records
  // the interrupted VU state in SPP so SRET can return to that lower mode.
  for (unsigned source : {2u, 6u, 10u}) {
    const std::string vu_where = "v-trap-vu-irq" + Dec(source);
    h->Reset();
    h->Write(kHideleg, UINT64_C(1) << source);
    h->Write(kVstvec, UINT64_C(0x8000'0000));
    h->Write(kVsstatus, 0);
    h->EnterVu(vu_where);
    Stim vu;
    vu.trap = true;
    vu.cause = (UINT64_C(1) << 63) | source;
    vu.epc = UINT64_C(0x3340);
    h->Cycle(vu);
    const Obs entry = h->Read(kSstatus);
    Require(entry.v == 1 && entry.priv == kPrivS, vu_where,
            "VU interrupt must enter VS privilege (v=" + Dec(entry.v) +
                " priv=" + Dec(entry.priv) + ")");
    Require(!entry.illegal && (entry.rdata & ((UINT64_C(1) << 8) | 2)) == 0,
            vu_where, "VS handler must read SPP=VU with interrupts masked");
    Require(h->ReadOk(kScause, vu_where) ==
                ((UINT64_C(1) << 63) | (source - 1)),
            vu_where, "VS handler must observe the translated interrupt cause");
    Require(h->ReadOk(kSepc, vu_where) == vu.epc, vu_where,
            "VS handler must observe the interrupted VU instruction");
    h->Sret(vu_where);
    const Obs resumed = h->Read(kMstatus);
    Require(resumed.v == 1 && resumed.priv == kPrivU, vu_where,
            "SRET must resume VU, not retain handler privilege");
    h->TrapToM(vu_where, 21);
  }
}

void PhaseTrapToHs(Harness* h) {
  const std::string where = "v-trap-hs";
  // A guest-page fault delegated by medeleg to HS: V clears, SPV/SPVP/GVA are
  // written, and htval carries the faulting GPA>>2 (Shtvala/hstatus rules).
  // medeleg/hedeleg are M-mode registers, so they are written before entering
  // HS.
  h->Write(kMedeleg, UINT64_C(1) << 21);    // load guest-page fault -> HS
  h->Write(kHedeleg, UINT64_C(0));          // never further to VS
  h->EnterMode(kPrivS, 0, where);
  h->Write(kStvec, UINT64_C(0x9000'0000));
  h->Write(kHtval, UINT64_C(0xbeef));       // seed so the trap's write is visible
  h->SretToVs(where);
  Stim s;
  s.trap = true;
  s.cause = 21;                             // load guest-page fault
  s.tval = UINT64_C(0x4000);                // faulting guest virtual address
  s.htval = UINT64_C(0x12345);              // faulting GPA >> 2
  s.epc = UINT64_C(0x2222);
  const Obs trap_o = h->Cycle(s);
  Obs o = h->Read(kMstatus);
  Require(o.v == 0 && o.priv == kPrivS, where,
          "a guest-page fault delegated to HS must clear V and enter HS (v=" +
              Dec(o.v) + " priv=" + Dec(o.priv) + ")");
  Require(trap_o.trap_target == UINT64_C(0x9000'0000), where,
          "the HS trap must vector through stvec (target " + Hex(trap_o.trap_target) + ")");
  Require((o.hstatus & kHstatusSPV) != 0, where,
          "hstatus.SPV must record V=1 for a trap out of VS");
  Require((o.hstatus & kHstatusSPVP) != 0, where,
          "hstatus.SPVP must record the VS nominal privilege (SPP=1)");
  Require((o.hstatus & kHstatusGVA) != 0, where,
          "hstatus.GVA must be set for a guest-page fault");
  Require(h->ReadOk(kHtval, where) == UINT64_C(0x12345), where,
          "htval must carry the faulting guest physical address >> 2");
  Require(h->ReadOk(kStval, where) == UINT64_C(0x4000), where,
          "stval must carry the faulting guest virtual address");
}
void PhaseTrapToHsNegative(Harness* h) {
  const std::string where = "v-trap-hs-neg";
  // The negative direction: a trap into HS that is not one of the guest-VA
  // classes clears hstatus.GVA and writes htval zero -- even if the (impossible)
  // htval input carries a value. This is the "For other traps, htval is set to
  // zero" rule (src/hypervisor.tex L1056) and the GVA rule (L332-L338).
  h->Write(kMedeleg, UINT64_C(1) << 2);     // illegal instruction -> HS
  h->Write(kHedeleg, UINT64_C(0));
  h->EnterMode(kPrivS, 0, where);
  h->Write(kStvec, UINT64_C(0x9000'0000));
  h->Write(kHstatus, kHstatusGVA);          // stale GVA that the trap must clear
  h->Write(kHtval, UINT64_C(0xbeef));
  h->SretToVs(where);
  Stim s;
  s.trap = true;
  s.cause = 2;                              // illegal instruction: not a VA class
  s.tval = 0;
  s.htval = 0;    // the core supplies zero for every non-guest trap (this test
                  // drives the CSR port directly; the core-side zero is checked
                  // by CASE=hypervisor.two_stage_run)
  s.epc = 0x3333;
  h->Cycle(s);
  Obs o = h->Read(kMstatus);
  Require(o.v == 0 && o.priv == kPrivS, where,
          "the illegal-instruction trap from VS must be taken in HS");
  Require((o.hstatus & kHstatusGVA) == 0, where,
          "hstatus.GVA must be clear for a trap that is not a guest-VA class");
  Require((o.hstatus & kHstatusSPV) != 0, where,
          "hstatus.SPV must still record V=1 for the trap out of VS");
  Require(h->ReadOk(kHtval, where) == 0, where,
          "a trap into HS must write htval even when its value is zero (the stale "
          "0xbeef must not survive)");
}

void PhaseTrapToM(Harness* h) {
  const std::string where = "v-trap-m";
  // With medeleg clear a trap from V=1 goes to M, which sets MPV=1, GVA and
  // clears V (src/hypervisor.tex L3046-L3066).
  h->EnterVs(where);
  Stim s;
  s.trap = true;
  s.cause = 21;
  s.tval = UINT64_C(0x5000);
  s.htval = UINT64_C(0x7777);
  s.epc = UINT64_C(0x4444);
  h->Cycle(s);
  const Obs o = h->Read(kMstatus);
  Require(o.v == 0 && o.priv == kPrivM, where,
          "a trap to M must clear V and enter M (v=" + Dec(o.v) + ")");
  Require((o.mstatus & kMstatusMPV) != 0, where,
          "mstatus.MPV must record V=1 for a trap into M");
  Require((o.mstatus & kMstatusGVA) != 0, where,
          "mstatus.GVA must be set for a guest-page fault into M");
  Require(h->ReadOk(kMcause, where) == 21, where,
          "mcause must be the load guest-page fault (21)");
  // A trap into M from V=0 must leave MPV=0 and GVA=0.
  Stim s2;
  s2.trap = true;
  s2.cause = 2;
  s2.epc = 0x5555;
  h->Cycle(s2);
  const Obs o2 = h->Read(kMstatus);
  Require((o2.mstatus & kMstatusMPV) == 0, where,
          "mstatus.MPV must be clear for a trap taken with V=0");
  Require((o2.mstatus & kMstatusGVA) == 0, where,
          "mstatus.GVA must be clear for a trap taken with V=0");
}

// An explicit HLV/HLVX/HSV access executes with V=0 (in M or HS), yet it writes
// a *guest* virtual address to tval. That is the case where GVA=1 while SPV=0
// (src/hypervisor.tex L332-L343 commentary), and mstatus.GVA takes the same rule
// on a trap into M (L2182-L2188). GVA follows the access, not the trap class and
// not the port, so each positive is paired with a plain-access negative.
void PhaseExplicitHFault(Harness* h) {
  const std::string where = "h-explicit-fault";
  const uint64_t guest_va = UINT64_C(0x7000);
  const uint64_t gpa_shr2 = UINT64_C(0x2222);
  const uint64_t htinst_pseudo = UINT64_C(0x3000);

  // Trap into M: the hart is in M-mode with V=0 and the faulting instruction was
  // an HLV (trap_gva_i). GVA must set while MPV stays 0.
  Stim m;
  m.trap = true;
  m.cause = 21;
  m.tval = guest_va;
  m.htval = gpa_shr2;
  m.gva = true;
  m.epc = UINT64_C(0x6000);
  h->Cycle(m);
  Obs o = h->Read(kMstatus);
  Require(o.priv == kPrivM, where, "the M delivery must enter M-mode");
  Require((o.mstatus & kMstatusGVA) != 0, where,
          "mstatus.GVA must be set for an explicit HLV fault taken with V=0");
  Require((o.mstatus & kMstatusMPV) == 0, where,
          "mstatus.MPV must stay 0 for a V=0 trap");
  Require(h->ReadOk(kMcause, where) == 21, where,
          "mcause must be the load guest-page fault");
  Require(h->ReadOk(kMtval, where) == guest_va, where,
          "mtval must carry the faulting guest virtual address");

  // The M-delivery negative: a plain M-mode page fault of the same VA class
  // with trap_gva_i low must clear the bit the positive just set.
  Stim mn;
  mn.trap = true;
  mn.cause = 13;
  mn.tval = guest_va;
  mn.epc = UINT64_C(0x6001);
  h->Cycle(mn);
  o = h->Read(kMstatus);
  Require((o.mstatus & kMstatusGVA) == 0, where,
          "mstatus.GVA must be clear for a plain page fault with no guest access");

  // Trap into HS: medeleg[21]/[13] send the faults to HS. V and SPV stay 0
  // because the access was made with V=0, but hstatus.GVA sets, and htinst
  // carries the implicit VS-stage pseudoinstruction the core supplied.
  h->Write(kMedeleg, (UINT64_C(1) << 21) | (UINT64_C(1) << 13));
  h->EnterMode(kPrivS, 0, where);
  h->Write(kStvec, UINT64_C(0x9000'0000));
  h->Write(kHstatus, 0);
  h->Write(kHtinst, UINT64_C(0xbeef));
  Stim s;
  s.trap = true;
  s.cause = 21;
  s.tval = guest_va;
  s.htval = gpa_shr2;
  s.htinst = htinst_pseudo;
  s.gva = true;
  s.epc = UINT64_C(0x6100);
  h->Cycle(s);
  o = h->Read(kMstatus);
  Require(o.v == 0 && o.priv == kPrivS, where,
          "the HS delivery must stay in HS with V=0");
  Require((o.hstatus & kHstatusGVA) != 0, where,
          "hstatus.GVA must be set for an explicit HLV fault even though SPV=0");
  Require((o.hstatus & kHstatusSPV) == 0, where,
          "hstatus.SPV must stay 0 for a fault of an access made with V=0");
  Require(h->ReadOk(kHtval, where) == gpa_shr2, where,
          "htval must carry the faulting guest physical address >> 2");
  Require(h->ReadOk(kHtinst, where) == htinst_pseudo, where,
          "htinst must carry the implicit VS-stage read pseudoinstruction");
  Require((o.mstatus & kMstatusGVA) == 0, where,
          "mstatus.GVA must stay clear on an HS delivery");

  // The HS negative: the same VA class with trap_gva_i low and a zero htinst
  // both clears GVA and overwrites the stale htinst.
  Stim n;
  n.trap = true;
  n.cause = 13;
  n.tval = guest_va;
  n.epc = UINT64_C(0x6101);
  h->Cycle(n);
  o = h->Read(kMstatus);
  Require((o.hstatus & kHstatusGVA) == 0, where,
          "hstatus.GVA must be clear for a plain page fault of a VA class");
  Require(h->ReadOk(kHtinst, where) == 0, where,
          "htinst must be written zero when no transformed instruction is supplied");
}

// M-mode's own copies of the guest trap metadata (src/hypervisor.tex
// L3094-L3106): mtval2 is written with the GPA>>2 and mtinst with the
// transformed instruction on a trap into M-mode, exactly as htval/htinst are
// for HS-mode. The regression distinguishes the two deliveries:
//   * an implicit VS-stage PTE read that guest-page-faults (V=1, nonzero
//     GPA>>2) must record the read pseudoinstruction 0x3000 in mtinst, not
//     zero -- the normative clause norm:H_trap_xtinst_guestpage;
//   * an ordinary guest direct fault of a different class must clear both
//     registers, so a stale software value cannot survive a trap;
//   * a guest-page fault delegated to HS writes htval/htinst, while entering
//     M later for observation is a separate trap that clears mtval2/mtinst;
//   * HS-mode and V=1 software cannot reach 0x34A/0x34B (M-mode only), and a
//     software write/read round-trips while reset clears both.
void PhaseMtinstMtval2(Harness* h) {
  const std::string where = "mtinst-mtval2";
  const uint64_t guest_va = UINT64_C(0x1'8000);
  const uint64_t gpa_shr2 = UINT64_C(0x0abc'def0);
  const uint64_t mtinst_software = UINT64_C(0x0000'2003'1234'5678);
  const uint64_t mtval2_software = UINT64_C(0x9dbc'feed'face'c0de);

  // Reset clears both registers.
  h->ExpectValue(kMtinst, 0, where, "mtinst resets to 0");
  h->ExpectValue(kMtval2, 0, where, "mtval2 resets to 0");

  // Software round-trip from M-mode: the registers are machine-level CSRs the
  // trap hardware shares with software, so a plain write must read back.
  h->ExpectWrite(kMtinst, mtinst_software, ~UINT64_C(0), 0, where,
                 "mtinst holds the value software wrote");
  h->ExpectWrite(kMtval2, mtval2_software, ~UINT64_C(0), 0, where,
                 "mtval2 holds the value software wrote");

  // Implicit VS-stage PTE read guest-page fault taken into M-mode from VS-mode
  // (V=1): mtval2 carries the faulting GPA>>2 and mtinst the RV64 read
  // pseudoinstruction; MPV records that the trap came from V=1.
  h->EnterVs(where);
  Stim vs;
  vs.trap = true;
  vs.cause = kCauseLoadGuestPageFault;
  vs.tval = guest_va;
  vs.htval = gpa_shr2;
  vs.htinst = kHtinstImplicitRead;
  vs.epc = UINT64_C(0x4000);
  h->Cycle(vs);
  const Obs m = h->Read(kMstatus);
  Require(m.priv == kPrivM && m.v == 0, where,
          "the implicit VS PTE fault must deliver to M-mode with V cleared");
  Require((m.mstatus & kMstatusMPV) != 0, where,
          "mstatus.MPV must record V=1 at the implicit VS PTE fault");
  Require(h->ReadOk(kMcause, where) == kCauseLoadGuestPageFault, where,
          "mcause must be the load guest-page fault of the implicit read");
  Require(h->ReadOk(kMtval, where) == guest_va, where,
          "mtval must carry the faulting guest virtual address");
  Require(h->ReadOk(kMtinst, where) == kHtinstImplicitRead, where,
          "mtinst must record the implicit VS PTE read pseudoinstruction 0x3000, "
          "not zero (norm:H_trap_xtinst_guestpage)");
  Require(h->ReadOk(kMtval2, where) == gpa_shr2, where,
          "mtval2 must carry the faulting GPA >> 2 for a nonzero-GPA implicit "
          "PTE fault");
  Require(h->ReadOk(kHtval, where) == 0, where,
          "the M delivery must not write the HS register htval");

  // An ordinary guest direct fault of a different class into M-mode: no
  // transformed instruction is supplied, so both registers are written zero
  // and the just-captured implicit-fault metadata cannot survive.
  Stim plain;
  plain.trap = true;
  plain.cause = 13;  // load page fault, no guest metadata
  plain.tval = guest_va;
  plain.epc = UINT64_C(0x4008);
  h->Cycle(plain);
  Require(h->ReadOk(kMtinst, where) == 0, where,
          "mtinst must be written zero for a trap that supplies no transformed "
          "instruction");
  Require(h->ReadOk(kMtval2, where) == 0, where,
          "mtval2 must be written zero for a non-guest-page trap");

  // A delegated guest-page fault exposes its metadata through the HS bank.
  // M-only software registers cannot be inspected from HS without another
  // M-mode trap, which itself overwrites both machine trap registers.
  h->Write(kMtinst, mtinst_software);
  h->Write(kMtval2, mtval2_software);
  h->Write(kMedeleg, UINT64_C(1) << kCauseInstrGuestPageFault);
  h->EnterMode(kPrivS, 0, where);
  Require(h->Read(kMstatus).priv == kPrivS, where, "MRET with MPP=S did not enter HS-mode");
  // HS-mode cannot reach the M-only registers at all.
  h->ReadIllegal(kMtinst, where);
  h->ReadIllegal(kMtval2, where);
  Stim hs;
  hs.trap = true;
  hs.cause = kCauseInstrGuestPageFault;
  hs.tval = guest_va;
  hs.htval = gpa_shr2;
  hs.htinst = kHtinstImplicitRead;
  hs.epc = UINT64_C(0x4010);
  h->Cycle(hs);
  Require(h->Read(kMstatus).priv == kPrivS, where,
          "the delegated guest-page fault must deliver to HS-mode");
  Require(h->ReadOk(kHtval, where) == gpa_shr2, where,
          "the delegated fault must write htval with the GPA >> 2");
  Require(h->ReadOk(kHtinst, where) == kHtinstImplicitRead, where,
          "the delegated fault must write htinst with the transformed instruction");
  // A subsequent ordinary M trap must clear machine metadata; it cannot be
  // used to infer the machine register values before that trap.
  h->TrapToM(where);
  h->ExpectValue(kMtinst, 0, where, "a subsequent ordinary M trap clears mtinst");
  h->ExpectValue(kMtval2, 0, where, "a subsequent ordinary M trap clears mtval2");

  // V=1 cannot reach the M-only registers either, and the exception stays a
  // plain illegal instruction: mtinst/mtval2 are not HS-qualified.
  h->Write(kMedeleg, 0);
  h->EnterVs(where);
  const Obs v_read = h->Read(kMtinst);
  Require(v_read.illegal && !v_read.virtual_insn, where,
          "a V=1 mtinst access must raise a plain illegal instruction");
  const Obs v_write = h->Write(kMtval2, 0);
  Require(v_write.wr_illegal && !v_write.virtual_insn, where,
          "a V=1 mtval2 write must be refused as a plain illegal instruction");
  h->TrapToM(where);

  // Reset clears both again, from a state where software had written them.
  h->Write(kMtinst, mtinst_software);
  h->Write(kMtval2, mtval2_software);
  h->Reset();
  h->ExpectValue(kMtinst, 0, where, "reset clears a software-written mtinst");
  h->ExpectValue(kMtval2, 0, where, "reset clears a software-written mtval2");
}

// Sstc pin: 1e0debba4a909dba7cce7a0e6879fd79b3b6e2b9,
// src/priv/sstc.adoc plus hypervisor vstimecmp/henvcfg and machine STCE/TM.
void PhaseVsTimer(Harness* h) {
  constexpr uint64_t stce = UINT64_C(1) << 63;
  const std::string where = "vs-timer";
  const auto timed = [&](uint16_t addr, uint64_t time, bool write,
                         uint64_t value, uint8_t op = 1) {
    Stim s;
    s.addr = addr;
    s.mtime = time;
    s.we = write;
    s.wdata = value;
    s.op = op;
    return h->Cycle(s);
  };
  const auto pending = [&](uint64_t time, bool expected, const char* name) {
    const Obs o = timed(kHip, time, false, 0);
    Require(!o.illegal && ((o.rdata & 0x40) != 0) == expected &&
                ((o.hip & 0x40) != 0) == expected,
            where, name);
  };
  const auto refuse = [&](uint16_t addr, bool virt, const char* name) {
    const Obs r = h->Read(addr);
    const Obs w = h->Write(addr, UINT64_C(0xdeadbeef01234567));
    Require(r.illegal && r.virtual_insn == virt &&
                w.wr_illegal && w.virtual_insn == virt && !w.irq_imminent,
            where, name);
  };
  const auto arm = [&](uint16_t addr, uint64_t time, uint64_t value,
                       bool expected, const char* name, uint8_t op = 1) {
    const Obs o = timed(addr, time, true, value, op);
    Require(!o.wr_illegal && o.irq_imminent == expected, where, name);
  };

  // M accesses ignore timer permission gates. STCE is hierarchically zero
  // under menvcfg.STCE; the other henvcfg fields are not part of this rule.
  h->ExpectValue(kVstimecmp, UINT64_MAX, where, "virtual compare reset");
  // STCE is hierarchically zeroed by menvcfg.STCE (src/priv/machine.adoc
  // norm:menvcfg_stce_zero_op). Only the STCE bit is asserted: the other
  // henvcfg fields have their own consumers and are not part of this rule.
  h->Write(kHenvcfg, UINT64_MAX);
  Require((h->ReadOk(kHenvcfg, where) & stce) == 0, where,
          "henvcfg.STCE must be read-only zero while menvcfg.STCE is zero");
  h->Write(kMenvcfg, stce);
  Require((h->ReadOk(kHenvcfg, where) & stce) == 0, where,
          "a henvcfg.STCE write made while menvcfg.STCE was zero must not arm later");
  h->Write(kHenvcfg, UINT64_MAX);
  Require((h->ReadOk(kHenvcfg, where) & stce) != 0, where,
          "henvcfg.STCE must be writable once menvcfg.STCE is set");
  h->Write(kMcounteren, 2);
  h->Write(kHcounteren, 2);
  h->Write(kMstateen0, kStateenEnvcfg);

  // Guest CSRRS/CSRRC use the guest compare, never the HS operand or storage.
  h->Write(kStimecmp, UINT64_C(0x1111222233334444));
  h->Write(kVstimecmp, UINT64_C(0x8123456789abcdef));
  h->EnterVs(where);
  h->ExpectValue(kStimecmp, UINT64_C(0x8123456789abcdef), where, "timer-alias guest read");
  h->Set(kStimecmp, UINT64_C(0x10));
  h->Clear(kStimecmp, UINT64_C(0x100));
  h->ExpectValue(kStimecmp, UINT64_C(0x8123456789abccff), where, "timer-alias guest read-modify-write");
  h->TrapToM(where);
  h->ExpectValue(kStimecmp, UINT64_C(0x1111222233334444), where, "timer-alias preserves HS storage");
  h->ExpectValue(kVstimecmp, UINT64_C(0x8123456789abccff), where, "timer-alias writes guest storage");

  // HS reaches both compares when machine gates allow, regardless of H gates.
  h->Write(kHenvcfg, 0);
  h->Write(kHcounteren, 0);
  h->Write(kVstimecmp, 100);
  pending(100, false, "timer-hierarchy H STCE disables automatic pending");
  h->EnterMode(kPrivS, 0, where);
  arm(kVstimecmp, 100, 100, false, "HS compare ignores H gates without arming");
  h->ExpectValue(kStimecmp, UINT64_C(0x1111222233334444), where, "HS has separate compare");
  h->TrapToM(where);

  // Exhaust the permission hierarchy, including simultaneous machine/guest
  // denial. Refused reads/writes must agree on cause and preserve both banks.
  for (unsigned gates = 0; gates < 16; ++gates) {
    const bool ms = (gates & 1) != 0;
    const bool mt = (gates & 2) != 0;
    const bool hs = (gates & 4) != 0;
    const bool ht = (gates & 8) != 0;
    h->Write(kMenvcfg, stce);
    h->Write(kHenvcfg, hs ? stce : 0);
    h->Write(kMenvcfg, ms ? stce : 0);
    h->Write(kMcounteren, mt ? 2 : 0);
    h->Write(kHcounteren, ht ? 2 : 0);
    h->Write(kStimecmp, 700);
    h->Write(kVstimecmp, 900);
    h->EnterMode(kPrivS, 0, where);
    if (ms && mt) {
      h->ExpectValue(kStimecmp, 700, where, "HS timer gate allows supervisor compare");
      h->ExpectValue(kVstimecmp, 900, where, "HS timer gate allows direct virtual compare");
    } else {
      refuse(kStimecmp, false, "HS compare machine gates raise illegal 2");
      refuse(kVstimecmp, false, "HS virtual compare machine gates raise illegal 2");
    }
    h->TrapToM(where);
    h->EnterVs(where);
    if (ms && mt && hs && ht) {
      h->ExpectValue(kStimecmp, 900, where, "VS timer hierarchy permits alias");
    } else {
      refuse(kStimecmp, ms && mt, "VS alias gate denial distinguishes illegal 2 from virtual 22");
    }
    refuse(kVstimecmp, ms && mt, "VS direct virtual compare is HS-qualified only with M gates");
    refuse(kHenvcfg, true, "VS direct H environment access raises virtual 22");
    h->TrapToM(where);
    h->EnterVu(where);
    refuse(kStimecmp, ms && mt, "VU cannot use supervisor timer alias");
    refuse(kVstimecmp, ms && mt, "VU direct virtual compare respects HS qualification");
    refuse(kHenvcfg, true, "VU direct H environment access raises virtual 22");
    h->TrapToM(where);
    h->EnterMode(kPrivU, 0, where);
    refuse(kStimecmp, false, "U compare access is illegal 2");
    refuse(kVstimecmp, false, "U virtual compare access is illegal 2");
    refuse(kHenvcfg, false, "U H environment access is illegal 2");
    h->TrapToM(where);
    h->ExpectValue(kStimecmp, 700, where, "refused writes preserve HS compare");
    h->ExpectValue(kVstimecmp, 900, where, "refused writes preserve virtual compare");
    Require(((h->ReadOk(kHenvcfg, where) & stce) != 0) == (ms && hs), where,
            "refused writes preserve the H STCE hierarchy");
  }
  h->Write(kMenvcfg, stce);
  h->Write(kMcounteren, 2);
  h->Write(kHcounteren, 2);
  h->Write(kHenvcfg, stce);
  h->Write(kMstateen0, 0);
  h->EnterMode(kPrivS, 0, where);
  refuse(kHenvcfg, false, "henvcfg is gated by mstateen0.ENVCFG");
  h->TrapToM(where);
  Require((h->ReadOk(kHenvcfg, where) & stce) != 0, where,
          "state-enable refusal preserves henvcfg.STCE");
  h->Write(kMstateen0, kStateenEnvcfg);

  // Independently selected boundaries prove offset use, negative offsets,
  // modulo wrap, equality and unsigned ordering; host compare stays unrelated.
  h->Write(kHvip, 0);
  h->Write(kHtimedelta, 37);
  h->Write(kVstimecmp, 130);
  pending(92, false, "timer-offset-positive future");
  pending(93, true, "timer-offset-positive equality");
  h->Write(kHtimedelta, UINT64_MAX - 40);  // -41
  h->Write(kVstimecmp, 60);
  pending(100, false, "timer-offset-negative future");
  pending(101, true, "timer-offset-negative equality");
  h->Write(kHtimedelta, 20);
  h->Write(kVstimecmp, 6);
  pending(UINT64_MAX - 14, false, "timer-offset-modwrap future");
  pending(UINT64_MAX - 13, true, "timer-offset-modwrap equality");
  h->Write(kHtimedelta, 0);
  h->Write(kVstimecmp, stce);
  pending(stce - 1, false, "timer-unsigned compare across bit63");
  pending(stce, true, "timer-unsigned compare equality at bit63");
  h->Write(kVstimecmp, stce - 1);
  pending(stce, true, "timer-unsigned time above signed boundary");
  h->Write(kHtimedelta, UINT64_C(0x8123456789abcdef));
  h->Write(kVstimecmp, UINT64_C(0x8123456789abcdf0));
  pending(0, false, "timer-full64 offset future");
  pending(1, true, "timer-full64 offset equality");

  // The automatic level works at V=0 and V=1, is read-only through HIP/VSIP,
  // and never overwrites the software injection register.
  h->Write(kHtimedelta, 0);
  h->Write(kVstimecmp, 100);
  h->Write(kHideleg, 0x40);
  Require(timed(kVsip, 100, false, 0).rdata == 0x20, where, "automatic vsip hideleg-shifted view V0");
  Require(timed(kHvip, 100, false, 0).rdata == 0, where, "automatic pending does not enter raw HVIP");
  timed(kHip, 100, true, 0);
  timed(kVsip, 100, true, 0);
  pending(100, true, "HIP/VSIP writes cannot clear automatic pending");
  h->Write(kHideleg, 0);
  Require(timed(kVsip, 100, false, 0).rdata == 0, where, "hideleg hides automatic STIP");
  h->Write(kHideleg, 0x40);
  h->EnterVs(where);
  Require(timed(kSip, 100, false, 0).rdata == 0x20, where, "automatic sip substituted view V1");
  timed(kSip, 100, true, 0);
  Require((timed(kSip, 100, false, 0).hip & 0x40) != 0, where, "guest SIP cannot clear automatic pending");
  arm(kStimecmp, 100, 101, false, "future guest compare clears without arming imminent");
  Require(timed(kSip, 100, false, 0).rdata == 0, where, "future guest compare clears timer level");
  h->TrapToM(where);
  h->Write(kHcounteren, 0);
  h->EnterVs(where);
  Require(timed(kSip, 101, false, 0).rdata == 0x20, where,
          "hcounteren gates compare access, not the automatic timer level");
  h->TrapToM(where);
  h->Write(kHcounteren, 2);
  h->Write(kHvip, 0x40);
  pending(100, true, "timer-manual injection survives future compare");
  h->ExpectValue(kHvip, 0x40, where, "raw HVIP retains manual timer injection");
  h->Write(kHenvcfg, 0);
  pending(100, true, "manual pending survives H timer disable");
  h->Write(kHvip, 0);
  pending(100, false, "clearing manual pending leaves no automatic H-disabled source");

  // Arming prediction includes each CSR capable of creating timer pending,
  // without predicting a refused or boundary-preempted write.
  h->Write(kVstimecmp, 100);
  arm(kHenvcfg, 100, stce, true, "henvcfg arming imminent");
  arm(kHenvcfg, 100, stce, false, "clearing H STCE is not imminent", 3);
  arm(kHenvcfg, 100, stce, true, "setting H STCE arms imminent", 2);
  arm(kVstimecmp, 100, 101, false, "future direct compare is not imminent");
  arm(kVstimecmp, 100, 100, true, "vstimecmp arming imminent");
  arm(kVstimecmp, 100, 2, false, "setting compare bits moves timer into future", 2);
  arm(kVstimecmp, 100, 2, true, "clearing compare bits arms timer imminent", 3);
  arm(kHtimedelta, 50, 50, true, "htimedelta arming imminent");
  arm(kHtimedelta, 50, 49, false, "future offset is not imminent");
  h->Write(kStimecmp, UINT64_MAX);
  h->Write(kMenvcfg, 0);
  pending(51, false, "M STCE disables automatic pending even with stored H STCE");
  Require((h->ReadOk(kHenvcfg, where) & stce) == 0, where,
          "M STCE masks stored H STCE to read-only zero");
  arm(kMenvcfg, 51, stce, true, "menvcfg reenable arms virtual timer imminent");
  h->EnterVs(where);
  arm(kStimecmp, 50, 99, true, "VS alias arming imminent");
  arm(kStimecmp, 50, 100, false, "VS alias future is not imminent");
  h->TrapToM(where);
  h->Write(kHtimedelta, 0);
  h->Write(kHenvcfg, 0);
  h->Write(kMenvcfg, 0);
  h->Write(kStimecmp, 100);
  arm(kMenvcfg, 100, stce, true, "menvcfg reenable arms HS timer imminent");
  Require(timed(kHip, 100, false, 0).stip, where, "HS timer remains independent of H gate");
  Stim preempt;
  preempt.addr = kVstimecmp;
  preempt.we = true;
  preempt.wdata = 0;
  preempt.trap = true;
  preempt.cause = 2;
  Require(!h->Cycle(preempt).irq_imminent, where, "preempted timer write is not imminent");
  h->ExpectValue(kVstimecmp, 100, where, "trap-preempted timer write preserves compare");
}

void PhaseExtensionState(Harness* h) {
  const std::string where = "extension-state";
  constexpr uint64_t fs_initial = UINT64_C(1) << 13;
  constexpr uint64_t vs_initial = UINT64_C(1) << 9;
  constexpr uint64_t fs_mask = UINT64_C(3) << 13;
  constexpr uint64_t vs_mask = UINT64_C(3) << 9;
  constexpr uint64_t sd = UINT64_C(1) << 63;
  h->Reset();
  h->Write(kMstatus, fs_initial | vs_initial);
  Require((h->ReadOk(kMstatus, where) & sd) == 0, where,
          "Initial extension state must read SD=0");
  h->Write(kMstatus, fs_mask);
  Require((h->ReadOk(kMstatus, where) & sd) != 0, where,
          "Dirty FS must read SD=1");
  h->Clear(kMstatus, sd);
  Require((h->ReadOk(kMstatus, where) & sd) != 0, where,
          "software cannot clear SD while FS is Dirty");
  h->Write(kMstatus, vs_mask);
  Require((h->ReadOk(kSstatus, where) & sd) != 0, where,
          "Dirty VS must be summarized in the supervisor view");
  h->Write(kMstatus, fs_initial | vs_initial);
  h->Write(kVsstatus, fs_mask);
  Require((h->ReadOk(kMstatus, where) & sd) == 0 &&
              (h->ReadOk(kVsstatus, where) & sd) != 0,
          where, "HS and VS summaries must reflect their own state banks");

  auto guest = [&](uint64_t host_fs, uint64_t guest_fs) {
    h->Reset();
    h->Write(kMstatus, fs_initial);
    h->Write(0x003, 0xA5); // Known FP state, not an unspecified reset value.
    h->Write(kVsstatus, guest_fs | vs_initial);
    h->EnterMode(kPrivS, host_fs | vs_initial, where);
    h->Write(kHstatus, 0x80);
    h->Set(kSstatus, UINT64_C(1) << 8);
    h->Sret(where);
    const Obs mode = h->Read(kMstatus);
    Require(mode.v == 1 && mode.priv == kPrivS, where,
            "the state experiment must execute in VS, not HS");
  };
  guest(fs_initial, fs_initial);
  h->Write(0x003, 0x5A);
  Require((h->ReadOk(kSstatus, where) & fs_mask) == fs_mask, where,
          "guest FP CSR modification must dirty VS FS");
  h->TrapToM(where, 21);
  Require((h->ReadOk(kMstatus, where) & fs_mask) == fs_mask, where,
          "guest FP CSR modification must also dirty HS FS");

  guest(fs_initial, fs_initial);
  Stim changed;
  changed.fp_dirty = true;
  changed.vec_dirty = true;
  h->Cycle(changed);
  Require((h->ReadOk(kSstatus, where) & (fs_mask | vs_mask | sd)) ==
              (fs_mask | vs_mask | sd),
          where, "guest retired FP/vector modifiers must dirty both guest fields");
  h->TrapToM(where, 21);
  Require((h->ReadOk(kMstatus, where) & (fs_mask | vs_mask | sd)) ==
              (fs_mask | vs_mask | sd),
          where, "guest modifiers must also dirty both HS fields");

  for (bool host_off : {false, true}) {
    guest(host_off ? 0 : fs_initial, host_off ? fs_initial : 0);
    for (uint16_t addr : {uint16_t(1), uint16_t(2), uint16_t(3)})
      h->ReadPlainIllegal(addr, where);
    Stim denied;
    denied.addr = 0x003;
    denied.we = true;
    denied.wdata = 0;
    const Obs refusal = h->Cycle(denied);
    Require(refusal.wr_illegal && !refusal.virtual_insn, where,
            "either Off FS bank must refuse FP CSR writes as illegal, not virtual");
    h->TrapToM(where, 21);
    h->Write(kMstatus, fs_initial);
    Require(h->ReadOk(0x003, where) == 0xA5, where,
            "an Off-state CSR attempt must preserve known FP state");
  }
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
  g_reporter = &reporter;
  mosaic::ClockDriver clk;
  Vmosaic_csr_tb dut;
  Harness harness(&dut, &clk, options.max_cycles);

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
    harness.Phase("time-offset");
    PhaseTimeOffset(&harness);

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

    // M53: the virtualization mode, its transitions, the V=1 substitution, the
    // virtual instruction and trap delivery to VS/HS/M. Each phase starts from
    // reset, so a defect in one does not leave the hart in a mode the next
    // phase did not choose.
    harness.Reset();
    harness.Phase("v-mode-sret");
    PhaseVModeSret(&harness);

    harness.Reset();
    harness.Phase("v-mode-mret");
    PhaseVModeMret(&harness);

    harness.Reset();
    harness.Phase("v-substitution");
    PhaseVSubstitution(&harness);

    harness.Reset();
    harness.Phase("v-sip-alias");
    PhaseSipAliasV(&harness);

    harness.Reset();
    harness.Phase("v-virtual-insn");
    PhaseVirtualInstruction(&harness);

    harness.Reset();
    harness.Phase("v-trap-vs");
    PhaseTrapToVs(&harness);

    harness.Reset();
    harness.Phase("v-trap-vs-irq");
    PhaseTrapToVsIrq(&harness);

    harness.Reset();
    harness.Phase("v-trap-hs");
    PhaseTrapToHs(&harness);

    harness.Reset();
    harness.Phase("v-trap-hs-neg");
    PhaseTrapToHsNegative(&harness);

    harness.Reset();
    harness.Phase("v-trap-m");
    PhaseTrapToM(&harness);

    harness.Reset();
    harness.Phase("h-explicit-fault");
    PhaseExplicitHFault(&harness);

    harness.Reset();
    harness.Phase("mtinst-mtval2");
    PhaseMtinstMtval2(&harness);

    harness.Reset();
    harness.Phase("vs-timer");
    PhaseVsTimer(&harness);
    harness.Reset();
    harness.Phase("extension-state");
    PhaseExtensionState(&harness);


    detail = "H mode and trap block holds: the virtualization mode V with SRET/MRET "
             "entry and exit, the V=1 CSR substitution, the virtual-instruction "
             "exception, trap delivery to VS/HS/M with hedeleg/hideleg, Shvstvala "
             "(vstval on a VS trap), Shtvala (htval on an HS guest-page fault), "
             "Shvsatpa/Shgatpa mode parity, Ssstateen, Shcounterenw, Shvstvecd, "
             "H-coupled Sstc CSR timers (not core IRQ acceptance) and the "
             "explicit-HLV fault GVA/htinst identity, the M/HS trap-metadata "
             "boundary (mtinst/mtval2 versus htinst/htval, implicit VS PTE read "
             "pseudoinstruction), " +
             Dec(harness.cycles()) + " cycles, every access, WARL and trap rule checked";
  } catch (const Failure& f) {
    reporter.Mismatch(f.what, "contract holds", "contract violated");
    passed = false;
    detail = "contract violated: " + f.what;
  }

  dut.final();
  reporter.Check(passed, "no contract violation in any phase");
  g_reporter = nullptr;
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
