// ============================================================================
// tb_core_fp_zfa.cpp -- CASE=core.zfhmin_program and CASE=core.zfa_program,
// the I-093 floating-point scalar slice.
//
// ------------------------------------------------------------------- what
//
// The Zfhmin and Zfa instructions are executed by the integrated core -- the
// same top CASE=core.b_program and CASE=core.zcb_program drive -- so every
// instruction runs through fetch, decode (the core's OP-FP overlay), rename's
// FP namespace, dispatch's FP class, the shared FP unit, writeback, and
// in-order retire. The data port is serviced by the shared
// `mosaic_ref::DataMem` model, so flh/fsh really move halfwords and a store's
// effect is read back from memory after the run.
//
// ------------------------------------------------------------- the oracle
//
// The expected values are written out from the ratified text, not taken from
// the DUT:
//
//   * Zfhmin: `flh`/`fsh` are LOAD-FP/STORE-FP funct3=001; `fmv.x.h` is OP-FP
//     funct7=1110010 rs2=0 funct3=0 (half -> integer, upper XLEN-16 bits are
//     copies of the sign bit); `fmv.h.x` is funct7=1111010 rs2=0 funct3=0
//     (integer -> half, NaN-boxed); `fcvt.s.h`/`fcvt.h.s` are funct7=0100000
//     rs2=2 and funct7=0100010 rs2=0; `fcvt.d.h`/`fcvt.h.d` are funct7=0100001
//     rs2=2 and funct7=0100010 rs2=1. Every one of those was confirmed against
//     `riscv/riscv-opcodes` (`extensions/rv_zfhmin`, `extensions/rv_d_zfhmin`)
//     and the Zfh chapter of the ISA manual. A half value in a register is
//     NaN-boxed inside a single: bits 63:16 are all ones, bits 15:0 the value.
//   * Zfa: the encoding of every instruction below is from
//     `riscv/riscv-opcodes` (`extensions/rv_f_zfa`, `extensions/rv_d_zfa`,
//     `extensions/rv32_d_zfa`) and Zfa chapter 23 of the ISA manual. The FLI
//     constant table is Table 37 of that chapter, quoted entry by entry in
//     rtl/core/fpu_vpu/mosaic_fpu.sv's `fp_fli`.
//   * The quiet comparisons are the point: `fleq`/`fltq` are `fle`/`flt` with
//     "quiet NaN inputs do not cause the invalid operation exception flag to be
//     set" (Zfa 23.6), so a quiet NaN operand gives a zero result with NO flag,
//     and only a signalling NaN sets NV.
//   * `fmvh.x.d` and `fmvp.d.x` are NOT part of the RV64 Zfa instruction set:
//     the ratified text defines both "for RV32 only". On this RV64 machine they
//     are reserved encodings and must be refused, which is exactly the reserved
//     phase this case drives for each of them.
//
// The expected half-precision values were computed with an integer reference
// (exact unpack, one rounding, the same five modes) and are literals here with
// the reasoning in the comment beside them.
//
// ------------------------------------------------------------- structure
//
// Each case is one straight-line program plus a list of reserved phases, each
// its own run on a fresh reset and a fresh MemoryModel: the shared startup, a
// defined preseed of the fault destination f1, the reserved encoding, then
// ECALL filler. Every FP operation is followed by `csrr x7,
// fflags` (the operation's precise flags, checked against a literal) and
// `csrrw x0, fflags, x0` (clear for the next operation), so the flags of each
// operation are observed separately rather than as a running OR.
//
// ------------------------------------------------- architectural termination
//
// The program ends in `ecall`, which raises the standard ecall-from-M
// exception (cause 11): the machine takes a precise trap to the handler the
// prologue installed in `mtvec` (Direct mode), and the handler records
// mcause/mepc/mtval into a RAM probe slot, writes the TOHOST pass code (the
// frozen end-of-run signal) and parks in a `jal x0, 0` spin. The driver
// therefore runs the machine until TOHOST is written, samples the trap stream
// (`o_trap_valid_o` with cause/epc/tval/target), the m-mode CSRs, and the
// probe slot. Nothing relies on an artificial STOP, on a WFI halt, or on any
// quiescence/free-set observation.
//
// A reserved phase is its own run on a fresh reset and a fresh MemoryModel: it
// installs the same handler, activates FS with a read-modify-write that
// preserves MPP (so the reservation, not an FS=Off refusal, is what traps),
// preseeds the fault destination f1 with the defined FLI 1.0 (so a wrong-path
// write to it is a real change against a defined value), places one reserved
// encoding in the program, and requires: one illegal-instruction trap (cause
// 2) whose mepc is the reserved encoding's own PC and whose mtval is its
// instruction bits, no register write on either trap event, and -- by the
// handler's skip-by-length `mret` -- exact recovery: execution resumes at the
// next instruction, the following ECALL filler raises ecall-from-M, and the
// handler exits through TOHOST with both trap entries in the probe slot.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <deque>
#include <string>
#include <utility>
#include <vector>

#include "Vmosaic_core_tb.h"
#include "event_tap.h"
#include "mem_ref.h"
#include "memory_model.h"
#include "sim_common.h"

namespace {

// ------------------------------------------------------------------ failure
struct Failure {
  std::string what;
};

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw Failure{where + ": " + detail};
}

std::string U64(uint64_t value) { return mosaic::Hex(value); }
std::string Dec(uint64_t value) { return std::to_string(value); }

// ------------------------------------------------------------- base encoders
constexpr uint32_t kOpImm = 0x13;  // 0010011
constexpr uint32_t kOpFp  = 0x53;  // 1010011
constexpr uint32_t kLoadFp = 0x07; // 0000111
constexpr uint32_t kStoreFp = 0x27;// 0100111
constexpr uint32_t kEcall = 0x00000073u;
constexpr uint32_t kMret  = 0x30200073u;
constexpr uint32_t kPark  = 0x0000006Fu;  // jal x0, 0: the legal spin park

// The handler protocol's addresses. The reset vector is pinned to 0x80000000
// by GeometryChecks, so the handler (past the program text), the probe slot
// the handler records into, and the frozen exit register are constants here.
constexpr uint64_t kHandlerPc = 0x80000400ull;
constexpr uint64_t kSlotBase  = 0x80000600ull;
constexpr uint64_t kToHost    = 0x80001000ull;  // MOSAIC_TOHOST

// mstatus's FS field (bits 14:13): 01 = Initial, the legal FP activation.
constexpr uint32_t kCsrMstatus = 0x300;
constexpr uint32_t kCsrMtvec   = 0x305;
constexpr uint32_t kCsrMepc    = 0x341;
constexpr uint32_t kCsrMcause  = 0x342;
constexpr uint32_t kCsrMtval   = 0x343;
// The privilege-spec exception causes this case drives.
constexpr uint64_t kExcIllegal = 2;
constexpr uint64_t kExcEcallM  = 11;

// A signed 12-bit immediate field silently truncates on overflow, which once
// made a CSR case drive its operand as zero without saying so (the
// tb_core_fp.cpp convention this guard follows).
[[noreturn]] void Imm12Fail(const char* what, int32_t imm) {
  Fail("encoder", std::string(what) + ": immediate " + std::to_string(imm) +
                      " does not fit the signed 12-bit field");
}
uint32_t EncAddi(uint32_t rd, uint32_t rs1, int32_t imm12) {
  if (imm12 < -2048 || imm12 > 2047) Imm12Fail("addi", imm12);
  return kOpImm | (rd << 7) | (rs1 << 15) |
         ((static_cast<uint32_t>(imm12) & 0xFFFu) << 20);
}
uint32_t EncSlli(uint32_t rd, uint32_t rs1, uint32_t shamt) {
  return kOpImm | (rd << 7) | (1u << 12) | (rs1 << 15) | ((shamt & 0x3Fu) << 20);
}
uint32_t EncAndi(uint32_t rd, uint32_t rs1, int32_t imm12) {
  if (imm12 < -2048 || imm12 > 2047) Imm12Fail("andi", imm12);
  return kOpImm | (rd << 7) | (7u << 12) | (rs1 << 15) |
         ((static_cast<uint32_t>(imm12) & 0xFFFu) << 20);
}
uint32_t EncLui(uint32_t rd, uint32_t imm20) {
  return 0x37u | (rd << 7) | ((imm20 & 0xFFFFFu) << 12);
}
uint32_t EncAuipc(uint32_t rd, uint32_t imm20) {
  return 0x17u | (rd << 7) | ((imm20 & 0xFFFFFu) << 12);
}
uint32_t EncCsrr(uint32_t rd, uint32_t csr) {   // csrrs rd, csr, x0
  return 0x73u | (rd << 7) | (2u << 12) | (csr << 20);
}
uint32_t EncCsrrs(uint32_t rd, uint32_t csr, uint32_t rs1) {
  return 0x73u | (rd << 7) | (2u << 12) | (rs1 << 15) | (csr << 20);
}
uint32_t EncCsrrw(uint32_t rd, uint32_t csr, uint32_t rs1) {
  return 0x73u | (rd << 7) | (1u << 12) | (rs1 << 15) | (csr << 20);
}
uint32_t EncCsrrw0(uint32_t csr) {              // csrrw x0, csr, x0
  return EncCsrrw(0, csr, 0);
}
uint32_t EncStore(unsigned f3, uint32_t rs2, uint32_t rs1, int32_t off) {
  if (off < -2048 || off > 2047) Imm12Fail("store", off);
  const uint32_t u = static_cast<uint32_t>(off) & 0xFFFu;
  return 0x23u | (f3 << 12) | (rs1 << 15) | (rs2 << 20) |
         ((u >> 5) << 25) | ((u & 0x1Fu) << 7);
}
uint32_t EncSd(uint32_t rs2, uint32_t rs1, int32_t off) {
  return EncStore(3, rs2, rs1, off);
}
uint32_t EncBr(unsigned f3, uint32_t rs1, uint32_t rs2, int32_t off) {
  const uint32_t o = static_cast<uint32_t>(off) & 0x1FFFu;
  return 0x63u | (f3 << 12) | (rs1 << 15) | (rs2 << 20) |
         (((o >> 5) & 0x3Fu) << 25) | (((o >> 12) & 1u) << 31) |
         (((o >> 1) & 0xFu) << 8);
}
uint32_t EncBne(uint32_t rs1, uint32_t rs2, int32_t off) {
  return EncBr(1, rs1, rs2, off);
}
uint32_t EncJal(uint32_t rd, int32_t off) {
  const uint32_t o = static_cast<uint32_t>(off) & 0x1FFFFFu;
  return 0x6Fu | (rd << 7) | (((o >> 12) & 0xFFu) << 12) |
         (((o >> 11) & 1u) << 20) | (((o >> 1) & 0x3FFu) << 21) |
         (((o >> 20) & 1u) << 31);
}

// OP-FP: funct7 | rs2 | rs1 | funct3 | rd | 1010011.
uint32_t OpFp(uint32_t f7, uint32_t rs2, uint32_t f3, uint32_t rd, uint32_t rs1) {
  return kOpFp | (rd << 7) | (f3 << 12) | (rs1 << 15) | (rs2 << 20) | (f7 << 25);
}
// LOAD-FP / STORE-FP.
uint32_t EncLoadFp(uint32_t f3, uint32_t fd, uint32_t rs1, int32_t imm) {
  if (imm < -2048 || imm > 2047) Imm12Fail("FP load", imm);
  return kLoadFp | (fd << 7) | (f3 << 12) | (rs1 << 15) |
         ((static_cast<uint32_t>(imm) & 0xFFFu) << 20);
}
uint32_t EncStoreFp(uint32_t f3, uint32_t fs2, uint32_t rs1, int32_t imm) {
  if (imm < -2048 || imm > 2047) Imm12Fail("FP store", imm);
  const uint32_t u = static_cast<uint32_t>(imm) & 0xFFFu;
  return kStoreFp | (f3 << 12) | (rs1 << 15) | (fs2 << 20) |
         ((u >> 5) << 25) | ((u & 0x1Fu) << 7);
}

// ---------------------------------------------------------- FP instruction set
// Rounding modes, in the instruction's rm encoding.
constexpr uint32_t kRne = 0, kRtz = 1, kRdn = 2, kRup = 3, kRmm = 4;
// fflags bit order, as mosaic_fpu emits them: {NV,DZ,OF,UF,NX}.
constexpr uint32_t kFnv = 0x10, kFdz = 0x08, kFof = 0x04, kFuf = 0x02, kFnx = 0x01;

// Zfhmin.
uint32_t Flh(uint32_t fd, uint32_t rs1, int32_t imm) { return EncLoadFp(1, fd, rs1, imm); }
uint32_t Fsh(uint32_t fs2, uint32_t rs1, int32_t imm) { return EncStoreFp(1, fs2, rs1, imm); }
uint32_t Flw(uint32_t fd, uint32_t rs1, int32_t imm) { return EncLoadFp(2, fd, rs1, imm); }
uint32_t Fld(uint32_t fd, uint32_t rs1, int32_t imm) { return EncLoadFp(3, fd, rs1, imm); }
uint32_t FmvXh(uint32_t rd, uint32_t fs1) { return OpFp(0x72, 0, 0, rd, fs1); }
uint32_t FmvHx(uint32_t fd, uint32_t rs1) { return OpFp(0x7A, 0, 0, fd, rs1); }
uint32_t FmvXd(uint32_t rd, uint32_t fs1) { return OpFp(0x71, 0, 0, rd, fs1); }
uint32_t FmvWx(uint32_t fd, uint32_t rs1) { return OpFp(0x78, 0, 0, fd, rs1); }
uint32_t FcvtSH(uint32_t fd, uint32_t fs1, uint32_t rm) { return OpFp(0x20, 2, rm, fd, fs1); }
uint32_t FcvtHS(uint32_t fd, uint32_t fs1, uint32_t rm) { return OpFp(0x22, 0, rm, fd, fs1); }
uint32_t FcvtDH(uint32_t fd, uint32_t fs1, uint32_t rm) { return OpFp(0x21, 2, rm, fd, fs1); }
uint32_t FcvtHD(uint32_t fd, uint32_t fs1, uint32_t rm) { return OpFp(0x22, 1, rm, fd, fs1); }

// Zfa.
uint32_t FliS(uint32_t fd, uint32_t imm) { return OpFp(0x78, 1, 0, fd, imm); }
uint32_t FliD(uint32_t fd, uint32_t imm) { return OpFp(0x79, 1, 0, fd, imm); }
uint32_t FminmS(uint32_t fd, uint32_t fs1, uint32_t fs2) { return OpFp(0x14, fs2, 2, fd, fs1); }
uint32_t FmaxmS(uint32_t fd, uint32_t fs1, uint32_t fs2) { return OpFp(0x14, fs2, 3, fd, fs1); }
uint32_t FminmD(uint32_t fd, uint32_t fs1, uint32_t fs2) { return OpFp(0x15, fs2, 2, fd, fs1); }
uint32_t FmaxmD(uint32_t fd, uint32_t fs1, uint32_t fs2) { return OpFp(0x15, fs2, 3, fd, fs1); }
uint32_t FleqS(uint32_t rd, uint32_t fs1, uint32_t fs2) { return OpFp(0x50, fs2, 4, rd, fs1); }
uint32_t FltqS(uint32_t rd, uint32_t fs1, uint32_t fs2) { return OpFp(0x50, fs2, 5, rd, fs1); }
uint32_t FroundS(uint32_t fd, uint32_t fs1, uint32_t rm) { return OpFp(0x20, 4, rm, fd, fs1); }
uint32_t FroundnxS(uint32_t fd, uint32_t fs1, uint32_t rm) { return OpFp(0x20, 5, rm, fd, fs1); }
uint32_t FroundD(uint32_t fd, uint32_t fs1, uint32_t rm) { return OpFp(0x21, 4, rm, fd, fs1); }
uint32_t FroundnxD(uint32_t fd, uint32_t fs1, uint32_t rm) { return OpFp(0x21, 5, rm, fd, fs1); }
uint32_t FcvtmodWD(uint32_t rd, uint32_t fs1) { return OpFp(0x61, 8, kRtz, rd, fs1); }

// ------------------------------------------------------------------ program
struct Insn {
  uint32_t word;
  std::string text;
  bool writes;            // writes an architectural register (integer or FP)
  int rd;                 // the destination index when `writes`
  uint64_t value;         // the value the register must carry afterwards
  bool is_store = false;  // the retire event carries is_store
  bool is_trap = false;   // the instruction raises a synchronous exception
  uint64_t trap_cause = 0;
  uint64_t trap_tval = 0;
};

// The shared trap handler, at kHandlerPc. M-mode, Direct-mode mtvec target.
//   * records {mcause, mepc, mtval} as three dwords at the probe pointer x6
//     and advances it by 24, so consecutive traps append distinct entries;
//   * an illegal-instruction trap (cause 2) is RECOVERED: mepc is advanced by
//     the faulting instruction's length (mtval's low two bits: 11 -> 4 bytes,
//     otherwise 2) and `mret` resumes at the next instruction;
//   * any other cause (the program's own `ecall`) exits: TOHOST <- 1, the
//     frozen end-of-run signal, then a `jal x0, 0` spin parks the hart. No
//     WFI, no STOP port: the exit protocol is exactly the TOHOST store.
// Register use: x6 is reserved for the probe pointer; x26-x30 are handler
// temporaries. The program's comparison results may use x25.
// The exit materializes TOHOST PC-relative (auipc + addi), because LUI alone
// sign-extends a bit-31 address into a fault.
std::vector<uint32_t> HandlerWords() {
  enum : uint32_t {
    kRdMcause, kStMcause, kRdMepc, kStMepc, kRdMtval, kStMtval, kBumpProbe,
    kLoadIllegal, kBrNotIllegal, kAndiLen, kLoadLen32, kBrCompressed, kSkip4,
    kJmpWrEpc, kSkip2, kWrMepc, kReturnSlot, kExit,
  };
  std::vector<uint32_t> w(kExit);
  w[kRdMcause]      = EncCsrr(26, kCsrMcause);        // x26 = mcause
  w[kStMcause]      = EncSd(26, 6, 0);                // slot[0] = mcause
  w[kRdMepc]        = EncCsrr(27, kCsrMepc);          // x27 = mepc
  w[kStMepc]        = EncSd(27, 6, 8);                // slot[1] = mepc
  w[kRdMtval]       = EncCsrr(28, kCsrMtval);         // x28 = mtval
  w[kStMtval]       = EncSd(28, 6, 16);               // slot[2] = mtval
  w[kBumpProbe]     = EncAddi(6, 6, 24);              // probe pointer += 24
  w[kLoadIllegal]   = EncAddi(29, 0, 2);              // x29 = illegal
  w[kBrNotIllegal]  = EncBne(26, 29, 4 * (kExit - kBrNotIllegal));
  w[kAndiLen]       = EncAndi(29, 28, 3);             // x29 = mtval & 3
  w[kLoadLen32]     = EncAddi(30, 0, 3);              // x30 = 3 (a 32-bit encoding)
  w[kBrCompressed]  = EncBne(29, 30, 4 * (kSkip2 - kBrCompressed));
  w[kSkip4]         = EncAddi(27, 27, 4);             // skip 4
  w[kJmpWrEpc]      = EncJal(0, 4 * (kWrMepc - kJmpWrEpc));
  w[kSkip2]         = EncAddi(27, 27, 2);             // skip 2
  w[kWrMepc]        = EncCsrrw(0, kCsrMepc, 27);      // mepc <- next instruction
  w[kReturnSlot]   = kMret;                          // resume
  const int64_t delta =
      static_cast<int64_t>(kToHost) -
      static_cast<int64_t>(kHandlerPc + 4ull * kExit);
  const uint32_t lo = static_cast<uint32_t>(delta) & 0xFFFu;
  const uint32_t hi = (static_cast<uint32_t>(delta) + 0x800u) >> 12;
  w.push_back(EncAuipc(29, hi & 0xFFFFFu));           // exit: x29 = TOHOST
  w.push_back(EncAddi(29, 29,
                      static_cast<int32_t>(lo) - ((lo & 0x800u) ? 0x1000 : 0)));
  w.push_back(EncAddi(30, 0, 1));                     // the pass code
  w.push_back(EncSd(30, 29, 0));                      // TOHOST <- 1
  w.push_back(kPark);                                 // spin: the legal park
  return w;
}

struct StoreCheck {
  const char* text;
  uint64_t addr;
  unsigned size;
  uint64_t data;
};

struct ReservedPhase {
  uint32_t word;
  const char* name;
};

struct Case {
  const char* id;
  std::vector<Insn> program;
  std::vector<ReservedPhase> reserved;
  std::vector<StoreCheck> stores;
  std::vector<std::pair<uint64_t, uint8_t>> data;
};

// The data region: 0x80000700, built into x9 by the program preamble.
constexpr uint64_t kDataBase = 0x80000700ull;

// A little program builder: every push records the value the destination must
// carry, so the driver's check is a comparison against a literal that came from
// the specification rather than from the DUT.
struct Prog {
  std::vector<Insn> insns;
  void I(uint32_t w, const char* t, int rd, uint64_t v, bool writes = true,
         bool st = false) {
    insns.push_back(Insn{w, t, writes, rd, v, st});
  }
  // csrr x7, fflags: the precise flags of everything retired so far since the
  // last clear. The label names the operation it follows, so a flag defect is
  // reported against the instruction that produced it rather than against a
  // bare CSR read.
  void Flags(uint64_t expected) {
    std::string label = "csrr x7, fflags";
    if (!insns.empty()) label += " after " + insns.back().text;
    insns.push_back(Insn{EncCsrr(7, 0x001), label, true, 7, expected});
  }
  // csrrw x0, fflags, x0: clear fflags for the next operation.
  void FlagsClear() {
    insns.push_back(Insn{EncCsrrw0(0x001), "csrrw x0, fflags, x0", false, 0, 0});
  }
  // The address preamble: x9 = 0x80000700.
  void DataBase() {
    I(EncAddi(9, 0, 1), "addi x9, x0, 1", 9, 1ull);
    I(EncSlli(9, 9, 31), "slli x9, x9, 31", 9, 0x80000000ull);
    I(EncAddi(9, 9, 0x700), "addi x9, x9, 0x700", 9, kDataBase);
  }
  // The termination: the standard ecall-from-M exception, taken by the
  // handler (cause 11, mtval 0).
  void Ecall() {
    insns.push_back(
        Insn{kEcall, "ecall", false, 0, 0, false, true, kExcEcallM, 0});
  }
};

// The architectural startup, shared verbatim by the main program and every
// reserved phase (each phase runs it on a fresh reset): FS <- Initial by an
// OR-in `csrrs` -- the field resets Off, so every FP instruction below needs
// the legal activation first, and the read-modify-write preserves mstatus.MPP
// where a raw `csrw` of a canned value would clobber it --, the Direct-mode
// trap handler installed in mtvec from an explicitly encoded source register,
// and the probe pointer the handler records through. All RAM pointers are
// formed with the ADDI-1/SLLI-31 pattern, because RV64 LUI sign-extends a
// bit-31 immediate.
std::vector<Insn> StartupWords() {
  Prog b;
  b.I(EncAddi(31, 0, 1), "addi x31, x0, 1", 31, 1ull);
  b.I(EncSlli(31, 31, 13), "slli x31, x31, 13", 31, 0x2000ull);
  b.I(EncCsrrs(0, kCsrMstatus, 31),
      "csrrs x0, mstatus, x31 (FS <- Initial, MPP preserved)", false, 0, 0);
  b.I(EncAddi(31, 0, 1), "addi x31, x0, 1", 31, 1ull);
  b.I(EncSlli(31, 31, 31), "slli x31, x31, 31", 31, 0x80000000ull);
  b.I(EncAddi(31, 31, 0x400), "addi x31, x31, 0x400", 31, kHandlerPc);
  b.I(EncCsrrw(0, kCsrMtvec, 31), "csrrw x0, mtvec, x31", false, 0, 0);
  b.I(EncAddi(6, 0, 1), "addi x6, x0, 1", 6, 1ull);
  b.I(EncSlli(6, 6, 31), "slli x6, x6, 31", 6, 0x80000000ull);
  b.I(EncAddi(6, 6, 0x600), "addi x6, x6, 0x600", 6, kSlotBase);
  return std::move(b.insns);
}

// ============================================================================
// CASE=core.zfhmin_program
// ============================================================================
Case BuildZfhmin() {
  Case c;
  c.id = "core.zfhmin_program";

  // Half values at 0x00..0x0D, singles at 0x10..0x3B, doubles at 0x40..0x6F.
  c.data = {
      {kDataBase + 0x00, 0x00}, {kDataBase + 0x01, 0x3C}, {kDataBase + 0x02, 0x00}, {kDataBase + 0x03, 0xC0},
      {kDataBase + 0x04, 0x01}, {kDataBase + 0x05, 0x7C}, {kDataBase + 0x06, 0x00}, {kDataBase + 0x07, 0x7E},
      {kDataBase + 0x08, 0x00}, {kDataBase + 0x09, 0x80}, {kDataBase + 0x0A, 0xFF}, {kDataBase + 0x0B, 0x7B},
      {kDataBase + 0x0C, 0x01}, {kDataBase + 0x0D, 0x00}, {kDataBase + 0x10, 0x00}, {kDataBase + 0x11, 0x00},
      {kDataBase + 0x12, 0x80}, {kDataBase + 0x13, 0x3F}, {kDataBase + 0x14, 0x00}, {kDataBase + 0x15, 0x10},
      {kDataBase + 0x16, 0x80}, {kDataBase + 0x17, 0x3F}, {kDataBase + 0x18, 0x00}, {kDataBase + 0x19, 0x30},
      {kDataBase + 0x1A, 0x80}, {kDataBase + 0x1B, 0x3F}, {kDataBase + 0x1C, 0x00}, {kDataBase + 0x1D, 0x10},
      {kDataBase + 0x1E, 0x80}, {kDataBase + 0x1F, 0xBF}, {kDataBase + 0x20, 0x00}, {kDataBase + 0x21, 0x00},
      {kDataBase + 0x22, 0x80}, {kDataBase + 0x23, 0x47}, {kDataBase + 0x24, 0x00}, {kDataBase + 0x25, 0xF0},
      {kDataBase + 0x26, 0x7F}, {kDataBase + 0x27, 0x47}, {kDataBase + 0x28, 0x00}, {kDataBase + 0x29, 0x00},
      {kDataBase + 0x2A, 0x00}, {kDataBase + 0x2B, 0x33}, {kDataBase + 0x2C, 0x00}, {kDataBase + 0x2D, 0x00},
      {kDataBase + 0x2E, 0x80}, {kDataBase + 0x2F, 0x33}, {kDataBase + 0x30, 0x00}, {kDataBase + 0x31, 0x00},
      {kDataBase + 0x32, 0xC0}, {kDataBase + 0x33, 0x33}, {kDataBase + 0x34, 0x00}, {kDataBase + 0x35, 0x00},
      {kDataBase + 0x36, 0xC0}, {kDataBase + 0x37, 0x7F}, {kDataBase + 0x38, 0x01}, {kDataBase + 0x39, 0x00},
      {kDataBase + 0x3A, 0x80}, {kDataBase + 0x3B, 0x7F}, {kDataBase + 0x40, 0x00}, {kDataBase + 0x41, 0x00},
      {kDataBase + 0x42, 0x00}, {kDataBase + 0x43, 0x00}, {kDataBase + 0x44, 0x00}, {kDataBase + 0x45, 0x00},
      {kDataBase + 0x46, 0xF0}, {kDataBase + 0x47, 0x3F}, {kDataBase + 0x48, 0x00}, {kDataBase + 0x49, 0x00},
      {kDataBase + 0x4A, 0x00}, {kDataBase + 0x4B, 0x00}, {kDataBase + 0x4C, 0x00}, {kDataBase + 0x4D, 0x02},
      {kDataBase + 0x4E, 0xF0}, {kDataBase + 0x4F, 0x3F}, {kDataBase + 0x50, 0x00}, {kDataBase + 0x51, 0x00},
      {kDataBase + 0x52, 0x00}, {kDataBase + 0x53, 0x00}, {kDataBase + 0x54, 0x00}, {kDataBase + 0x55, 0x00},
      {kDataBase + 0x56, 0x60}, {kDataBase + 0x57, 0x3E}, {kDataBase + 0x58, 0x00}, {kDataBase + 0x59, 0x00},
      {kDataBase + 0x5A, 0x00}, {kDataBase + 0x5B, 0x00}, {kDataBase + 0x5C, 0x00}, {kDataBase + 0x5D, 0x00},
      {kDataBase + 0x5E, 0x78}, {kDataBase + 0x5F, 0x3E}, {kDataBase + 0x60, 0x00}, {kDataBase + 0x61, 0x00},
      {kDataBase + 0x62, 0x00}, {kDataBase + 0x63, 0x00}, {kDataBase + 0x64, 0x00}, {kDataBase + 0x65, 0x00},
      {kDataBase + 0x66, 0xF8}, {kDataBase + 0x67, 0x7F}, {kDataBase + 0x68, 0x01}, {kDataBase + 0x69, 0x00},
      {kDataBase + 0x6A, 0x00}, {kDataBase + 0x6B, 0x00}, {kDataBase + 0x6C, 0x00}, {kDataBase + 0x6D, 0x00},
      {kDataBase + 0x6E, 0xF0}, {kDataBase + 0x6F, 0x7F},
  };

  Prog p;
  p.insns = StartupWords();
  p.DataBase();

  // ---- flh: the 16-bit value is NaN-boxed with a 48-bit box ----
  p.I(Flh(1, 9, 0x00), "flh f1, 0(x9)", 1, 0xFFFFFFFFFFFF3C00ull);
  p.I(Flh(2, 9, 0x02), "flh f2, 2(x9)", 2, 0xFFFFFFFFFFFFC000ull);
  // The payload of a non-canonical NaN is preserved: flh transfers bits.
  p.I(Flh(3, 9, 0x04), "flh f3, 4(x9)", 3, 0xFFFFFFFFFFFF7C01ull);
  p.I(Flh(4, 9, 0x06), "flh f4, 6(x9)", 4, 0xFFFFFFFFFFFF7E00ull);
  p.I(Flh(5, 9, 0x08), "flh f5, 8(x9)", 5, 0xFFFFFFFFFFFF8000ull);
  p.I(Flh(6, 9, 0x0A), "flh f6, 10(x9)", 6, 0xFFFFFFFFFFFF7BFFull);
  p.I(Flh(7, 9, 0x0C), "flh f7, 12(x9)", 7, 0xFFFFFFFFFFFF0001ull);
  // f0 is a genuine FP destination: the retire event must carry a register
  // write to index 0 with the boxed value, exactly as for f1..f31, so a
  // mutant that folds f0 into the hardwired integer zero loses the write and
  // the value in the event stream the driver checks.
  p.I(Flh(0, 9, 0x0C), "flh f0, 12(x9)", 0, 0xFFFFFFFFFFFF0001ull);

  // ---- fsh: only the low 16 bits reach memory ----
  p.I(Fsh(1, 9, 0x70), "fsh f1, 0x70(x9)", 0, 0, false, true);
  p.I(Fsh(6, 9, 0x72), "fsh f6, 0x72(x9)", 0, 0, false, true);

  // ---- fmv.x.h (sign-extended) / fmv.h.x (NaN-boxed) ----
  p.I(FmvXh(10, 2), "fmv.x.h x10, f2", 10, 0xFFFFFFFFFFFFC000ull);
  p.I(FmvHx(8, 10), "fmv.h.x f8, x10", 8, 0xFFFFFFFFFFFFC000ull);
  p.I(FmvXh(11, 6), "fmv.x.h x11, f6", 11, 0x0000000000007BFFull);
  p.I(FmvHx(9, 11), "fmv.h.x f9, x11", 9, 0xFFFFFFFFFFFF7BFFull);
  // A boxed *single* is not a boxed half: bits 63:16 are not all ones, so the
  // half operand rule makes it the canonical half NaN.
  p.I(EncLui(12, 0x3F800), "lui x12, 0x3F800", 12, 0x000000003F800000ull);
  p.I(FmvWx(10, 12), "fmv.w.x f10, x12", 10, 0xFFFFFFFF3F800000ull);
  p.I(FmvXh(13, 10), "fmv.x.h x13, f10 (unboxed half)", 13,
      0x0000000000007E00ull);

  // ---- fcvt.s.h: half -> single, exact ----
  p.FlagsClear();
  p.I(FcvtSH(11, 1, kRne), "fcvt.s.h f11, f1", 11, 0xFFFFFFFF3F800000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FcvtSH(12, 5, kRne), "fcvt.s.h f12, f5 (-0)", 12, 0xFFFFFFFF80000000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FcvtSH(13, 4, kRne), "fcvt.s.h f13, f4 (qNaN)", 13, 0xFFFFFFFF7FC00000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FcvtSH(14, 3, kRne), "fcvt.s.h f14, f3 (sNaN)", 14, 0xFFFFFFFF7FC00000ull);
  p.Flags(kFnv);
  p.FlagsClear();
  p.I(FcvtSH(15, 6, kRne), "fcvt.s.h f15, f6 (65504)", 15, 0xFFFFFFFF477FE000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FcvtSH(16, 7, kRne), "fcvt.s.h f16, f7 (2^-24)", 16, 0xFFFFFFFF33800000ull);
  p.Flags(0);
  p.FlagsClear();

  // ---- fcvt.d.h: half -> double, exact ----
  p.I(FcvtDH(17, 1, kRne), "fcvt.d.h f17, f1", 17, 0x3FF0000000000000ull);
  p.I(FcvtDH(18, 2, kRne), "fcvt.d.h f18, f2", 18, 0xC000000000000000ull);
  p.I(FcvtDH(19, 7, kRne), "fcvt.d.h f19, f7 (2^-24)", 19, 0x3E70000000000000ull);
  p.Flags(0);
  p.FlagsClear();

  // ---- fcvt.h.s: single -> half, one rounding ----
  p.I(Flw(20, 9, 0x10), "flw f20, 0x10(x9)", 20, 0xFFFFFFFF3F800000ull);
  p.I(Flw(21, 9, 0x14), "flw f21, 0x14(x9)", 21, 0xFFFFFFFF3F801000ull);
  p.I(Flw(22, 9, 0x18), "flw f22, 0x18(x9)", 22, 0xFFFFFFFF3F803000ull);
  p.I(Flw(23, 9, 0x1C), "flw f23, 0x1C(x9)", 23, 0xFFFFFFFFBF801000ull);
  p.I(Flw(24, 9, 0x20), "flw f24, 0x20(x9)", 24, 0xFFFFFFFF47800000ull);
  p.I(Flw(25, 9, 0x24), "flw f25, 0x24(x9)", 25, 0xFFFFFFFF477FF000ull);
  p.I(Flw(26, 9, 0x28), "flw f26, 0x28(x9)", 26, 0xFFFFFFFF33000000ull);
  p.I(Flw(27, 9, 0x2C), "flw f27, 0x2C(x9)", 27, 0xFFFFFFFF33800000ull);
  p.I(Flw(28, 9, 0x30), "flw f28, 0x30(x9)", 28, 0xFFFFFFFF33C00000ull);
  p.I(Flw(29, 9, 0x34), "flw f29, 0x34(x9)", 29, 0xFFFFFFFF7FC00000ull);
  p.I(Flw(30, 9, 0x38), "flw f30, 0x38(x9)", 30, 0xFFFFFFFF7F800001ull);

  p.FlagsClear();
  p.I(FcvtHS(1, 20, kRne), "fcvt.h.s f1, f20, rne (1.0)", 1, 0xFFFFFFFFFFFF3C00ull);
  p.Flags(0);
  p.FlagsClear();
  // 1 + 2^-11 is the exact midpoint of 1.0 and 1 + 2^-10; RNE takes the even
  // one (1.0), RMM the larger.
  p.I(FcvtHS(2, 21, kRne), "fcvt.h.s f2, f21, rne (tie)", 2, 0xFFFFFFFFFFFF3C00ull);
  p.Flags(kFnx);
  p.FlagsClear();
  p.I(FcvtHS(3, 21, kRup), "fcvt.h.s f3, f21, rup", 3, 0xFFFFFFFFFFFF3C01ull);
  p.Flags(kFnx);
  p.FlagsClear();
  p.I(FcvtHS(4, 21, kRmm), "fcvt.h.s f4, f21, rmm", 4, 0xFFFFFFFFFFFF3C01ull);
  p.Flags(kFnx);
  p.FlagsClear();
  // 1 + 3*2^-11 is the midpoint of 1 + 2^-10 (odd) and 1 + 2^-9; RNE takes the
  // even one (1 + 2^-9).
  p.I(FcvtHS(5, 22, kRne), "fcvt.h.s f5, f22, rne (tie)", 5, 0xFFFFFFFFFFFF3C02ull);
  p.Flags(kFnx);
  p.FlagsClear();
  p.I(FcvtHS(6, 23, kRdn), "fcvt.h.s f6, f23, rdn", 6, 0xFFFFFFFFFFFFBC01ull);
  p.Flags(kFnx);
  p.FlagsClear();
  p.I(FcvtHS(7, 23, kRup), "fcvt.h.s f7, f23, rup", 7, 0xFFFFFFFFFFFFBC00ull);
  p.Flags(kFnx);
  p.FlagsClear();
  // Overflow: 65536 is above the largest finite half, and 65520 is its
  // midpoint; RNE overflows to infinity, RTZ to the largest finite.
  p.I(FcvtHS(8, 24, kRne), "fcvt.h.s f8, f24, rne (65536)", 8, 0xFFFFFFFFFFFF7C00ull);
  p.Flags(kFof | kFnx);
  p.FlagsClear();
  p.I(FcvtHS(9, 25, kRne), "fcvt.h.s f9, f25, rne (65520)", 9, 0xFFFFFFFFFFFF7C00ull);
  p.Flags(kFof | kFnx);
  p.FlagsClear();
  p.I(FcvtHS(10, 25, kRtz), "fcvt.h.s f10, f25, rtz", 10, 0xFFFFFFFFFFFF7BFFull);
  // RTZ truncates 65520 to the largest finite half, which is not above the
  // largest finite, so the unbounded rounded result does not exceed the format
  // and OF is NOT raised (IEEE 754-2019's overflow definition); NX is.
  p.Flags(kFnx);
  p.FlagsClear();
  // Underflow: 2^-25 is half the smallest subnormal.
  p.I(FcvtHS(11, 26, kRne), "fcvt.h.s f11, f26, rne (2^-25)", 11, 0xFFFFFFFFFFFF0000ull);
  p.Flags(kFuf | kFnx);
  p.FlagsClear();
  p.I(FcvtHS(12, 26, kRup), "fcvt.h.s f12, f26, rup", 12, 0xFFFFFFFFFFFF0001ull);
  p.Flags(kFuf | kFnx);
  p.FlagsClear();
  // An exact subnormal carries no UF.
  p.I(FcvtHS(13, 27, kRne), "fcvt.h.s f13, f27, rne (2^-24)", 13, 0xFFFFFFFFFFFF0001ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FcvtHS(14, 28, kRne), "fcvt.h.s f14, f28, rne (1.5*2^-24)", 14, 0xFFFFFFFFFFFF0002ull);
  p.Flags(kFuf | kFnx);
  p.FlagsClear();
  p.I(FcvtHS(15, 29, kRne), "fcvt.h.s f15, f29, rne (qNaN)", 15, 0xFFFFFFFFFFFF7E00ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FcvtHS(16, 30, kRne), "fcvt.h.s f16, f30, rne (sNaN)", 16, 0xFFFFFFFFFFFF7E00ull);
  p.Flags(kFnv);
  p.FlagsClear();

  // ---- fcvt.h.d: double -> half, one rounding ----
  p.I(Fld(17, 9, 0x40), "fld f17, 0x40(x9)", 17, 0x3FF0000000000000ull);
  p.I(Fld(18, 9, 0x48), "fld f18, 0x48(x9)", 18, 0x3FF0020000000000ull);
  p.I(Fld(19, 9, 0x50), "fld f19, 0x50(x9)", 19, 0x3E60000000000000ull);
  p.I(Fld(20, 9, 0x58), "fld f20, 0x58(x9)", 20, 0x3E78000000000000ull);
  p.I(Fld(21, 9, 0x60), "fld f21, 0x60(x9)", 21, 0x7FF8000000000000ull);
  p.I(Fld(22, 9, 0x68), "fld f22, 0x68(x9)", 22, 0x7FF0000000000001ull);
  p.FlagsClear();
  p.I(FcvtHD(23, 17, kRne), "fcvt.h.d f23, f17, rne (1.0)", 23, 0xFFFFFFFFFFFF3C00ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FcvtHD(24, 18, kRne), "fcvt.h.d f24, f18, rne (tie)", 24, 0xFFFFFFFFFFFF3C00ull);
  p.Flags(kFnx);
  p.FlagsClear();
  p.I(FcvtHD(25, 18, kRup), "fcvt.h.d f25, f18, rup", 25, 0xFFFFFFFFFFFF3C01ull);
  p.Flags(kFnx);
  p.FlagsClear();
  p.I(FcvtHD(26, 19, kRup), "fcvt.h.d f26, f19, rup (2^-25)", 26, 0xFFFFFFFFFFFF0001ull);
  p.Flags(kFuf | kFnx);
  p.FlagsClear();
  p.I(FcvtHD(27, 20, kRne), "fcvt.h.d f27, f20, rne (1.5*2^-24)", 27, 0xFFFFFFFFFFFF0002ull);
  p.Flags(kFuf | kFnx);
  p.FlagsClear();
  p.I(FcvtHD(28, 21, kRne), "fcvt.h.d f28, f21, rne (qNaN)", 28, 0xFFFFFFFFFFFF7E00ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FcvtHD(29, 22, kRne), "fcvt.h.d f29, f22, rne (sNaN)", 29, 0xFFFFFFFFFFFF7E00ull);
  p.Flags(kFnv);
  p.FlagsClear();

  p.Ecall();

  c.program = p.insns;
  c.stores = {
      {"fsh f1, 0x70(x9)", kDataBase + 0x70, 2, 0x3C00},
      {"fsh f6, 0x72(x9)", kDataBase + 0x72, 2, 0x7BFF},
  };

  // Reserved encodings. Each must be refused: a reserved rounding mode on a
  // conversion, a wrong rs2 on a move, and the two RV32-only Zfa forms.
  c.reserved = {
      {FcvtSH(1, 2, 5), "fcvt.s.h rm=101 (reserved rounding mode)"},
      {FcvtHS(1, 2, 6), "fcvt.h.s rm=110 (reserved rounding mode)"},
      {FcvtHD(1, 2, 5), "fcvt.h.d rm=101 (reserved rounding mode)"},
      {OpFp(0x72, 1, 0, 1, 2), "fmv.x.h rs2=1 (reserved)"},
      {OpFp(0x7A, 1, 0, 1, 2), "fmv.h.x rs2=1 (reserved)"},
      // fmvh.x.d: OP-FP funct7=1110001 rs2=1 funct3=0 -- "for RV32 only".
      {OpFp(0x71, 1, 0, 1, 2), "fmvh.x.d (RV32-only, reserved on RV64)"},
      // OP-FP-LOAD/OP-FP-STORE funct3=100 is neither a scalar FP load/store
      // (001/010/011) nor a vector one (000/101/110/111), so it is reserved.
      {EncLoadFp(4, 1, 2, 0), "OP-FP-LOAD funct3=100 (reserved)"},
      {EncStoreFp(4, 1, 2, 0), "OP-FP-STORE funct3=100 (reserved)"},
  };
  return c;
}

// ============================================================================
// CASE=core.zfa_program
// ============================================================================
Case BuildZfa() {
  Case c;
  c.id = "core.zfa_program";

  // singles at 0x00..0x2F, doubles at 0x40..0x8F.
  c.data = {
      {kDataBase + 0x00, 0x00}, {kDataBase + 0x01, 0x00}, {kDataBase + 0x02, 0x80}, {kDataBase + 0x03, 0x3F},
      {kDataBase + 0x04, 0x00}, {kDataBase + 0x05, 0x00}, {kDataBase + 0x06, 0x00}, {kDataBase + 0x07, 0x40},
      {kDataBase + 0x08, 0x00}, {kDataBase + 0x09, 0x00}, {kDataBase + 0x0A, 0x00}, {kDataBase + 0x0B, 0x00},
      {kDataBase + 0x0C, 0x00}, {kDataBase + 0x0D, 0x00}, {kDataBase + 0x0E, 0x00}, {kDataBase + 0x0F, 0x80},
      {kDataBase + 0x10, 0x00}, {kDataBase + 0x11, 0x00}, {kDataBase + 0x12, 0xC0}, {kDataBase + 0x13, 0x7F},
      {kDataBase + 0x14, 0x01}, {kDataBase + 0x15, 0x00}, {kDataBase + 0x16, 0x80}, {kDataBase + 0x17, 0x7F},
      {kDataBase + 0x18, 0x00}, {kDataBase + 0x19, 0x00}, {kDataBase + 0x1A, 0xC0}, {kDataBase + 0x1B, 0x3F},
      {kDataBase + 0x1C, 0x00}, {kDataBase + 0x1D, 0x00}, {kDataBase + 0x1E, 0x20}, {kDataBase + 0x1F, 0x40},
      {kDataBase + 0x20, 0x00}, {kDataBase + 0x21, 0x00}, {kDataBase + 0x22, 0xC0}, {kDataBase + 0x23, 0xBF},
      {kDataBase + 0x24, 0x00}, {kDataBase + 0x25, 0x00}, {kDataBase + 0x26, 0xA0}, {kDataBase + 0x27, 0x3F},
      {kDataBase + 0x28, 0x00}, {kDataBase + 0x29, 0x00}, {kDataBase + 0x2A, 0x80}, {kDataBase + 0x2B, 0x7F},
      {kDataBase + 0x2C, 0x00}, {kDataBase + 0x2D, 0x00}, {kDataBase + 0x2E, 0x00}, {kDataBase + 0x2F, 0x3F},
      {kDataBase + 0x40, 0x00}, {kDataBase + 0x41, 0x00}, {kDataBase + 0x42, 0x00}, {kDataBase + 0x43, 0x00},
      {kDataBase + 0x44, 0x00}, {kDataBase + 0x45, 0x00}, {kDataBase + 0x46, 0xF0}, {kDataBase + 0x47, 0x3F},
      {kDataBase + 0x48, 0x00}, {kDataBase + 0x49, 0x00}, {kDataBase + 0x4A, 0x00}, {kDataBase + 0x4B, 0x00},
      {kDataBase + 0x4C, 0x00}, {kDataBase + 0x4D, 0x00}, {kDataBase + 0x4E, 0x00}, {kDataBase + 0x4F, 0x40},
      {kDataBase + 0x50, 0x00}, {kDataBase + 0x51, 0x00}, {kDataBase + 0x52, 0x00}, {kDataBase + 0x53, 0x00},
      {kDataBase + 0x54, 0x00}, {kDataBase + 0x55, 0x00}, {kDataBase + 0x56, 0xF8}, {kDataBase + 0x57, 0x3F},
      {kDataBase + 0x58, 0x00}, {kDataBase + 0x59, 0x00}, {kDataBase + 0x5A, 0x00}, {kDataBase + 0x5B, 0x00},
      {kDataBase + 0x5C, 0x00}, {kDataBase + 0x5D, 0x00}, {kDataBase + 0x5E, 0xE0}, {kDataBase + 0x5F, 0x41},
      {kDataBase + 0x60, 0x00}, {kDataBase + 0x61, 0x00}, {kDataBase + 0x62, 0x00}, {kDataBase + 0x63, 0x00},
      {kDataBase + 0x64, 0x00}, {kDataBase + 0x65, 0x00}, {kDataBase + 0x66, 0xF0}, {kDataBase + 0x67, 0x41},
      {kDataBase + 0x68, 0x00}, {kDataBase + 0x69, 0x00}, {kDataBase + 0x6A, 0x00}, {kDataBase + 0x6B, 0x00},
      {kDataBase + 0x6C, 0x00}, {kDataBase + 0x6D, 0x00}, {kDataBase + 0x6E, 0xF8}, {kDataBase + 0x6F, 0xBF},
      {kDataBase + 0x78, 0x00}, {kDataBase + 0x79, 0x00}, {kDataBase + 0x7A, 0x00}, {kDataBase + 0x7B, 0x00},
      {kDataBase + 0x7C, 0x00}, {kDataBase + 0x7D, 0x00}, {kDataBase + 0x7E, 0xF8}, {kDataBase + 0x7F, 0x7F},
      {kDataBase + 0x80, 0x00}, {kDataBase + 0x81, 0x00}, {kDataBase + 0x82, 0x00}, {kDataBase + 0x83, 0x00},
      {kDataBase + 0x84, 0x00}, {kDataBase + 0x85, 0x00}, {kDataBase + 0x86, 0xF0}, {kDataBase + 0x87, 0x7F},
      {kDataBase + 0x88, 0x00}, {kDataBase + 0x89, 0x00}, {kDataBase + 0x8A, 0x20}, {kDataBase + 0x8B, 0x00},
      {kDataBase + 0x8C, 0x00}, {kDataBase + 0x8D, 0x00}, {kDataBase + 0x8E, 0xE0}, {kDataBase + 0x8F, 0x41},
  };

  Prog p;
  p.insns = StartupWords();
  p.DataBase();

  // ---- fli.s / fli.d: the Table 37 constants (entry 1 differs by format) ----
  // The clear makes the observation below independent of the CSR's reset
  // value: fli itself never sets a flag.
  p.FlagsClear();
  p.I(FliS(1, 0), "fli.s f1, -1.0", 1, 0xFFFFFFFFBF800000ull);
  p.I(FliS(2, 1), "fli.s f2, min normal", 2, 0xFFFFFFFF00800000ull);
  p.I(FliS(3, 9), "fli.s f3, 0.3125", 3, 0xFFFFFFFF3EA00000ull);
  p.I(FliS(4, 16), "fli.s f4, 1.0", 4, 0xFFFFFFFF3F800000ull);
  p.I(FliS(5, 22), "fli.s f5, 3.0", 5, 0xFFFFFFFF40400000ull);
  p.I(FliS(6, 30), "fli.s f6, +inf", 6, 0xFFFFFFFF7F800000ull);
  p.I(FliS(7, 31), "fli.s f7, canonical NaN", 7, 0xFFFFFFFF7FC00000ull);
  p.I(FliD(8, 0), "fli.d f8, -1.0", 8, 0xBFF0000000000000ull);
  p.I(FliD(9, 1), "fli.d f9, min normal", 9, 0x0010000000000000ull);
  p.I(FliD(10, 9), "fli.d f10, 0.3125", 10, 0x3FD4000000000000ull);
  p.I(FliD(11, 16), "fli.d f11, 1.0", 11, 0x3FF0000000000000ull);
  p.I(FliD(12, 22), "fli.d f12, 3.0", 12, 0x4008000000000000ull);
  p.I(FliD(13, 30), "fli.d f13, +inf", 13, 0x7FF0000000000000ull);
  p.I(FliD(14, 31), "fli.d f14, canonical NaN", 14, 0x7FF8000000000000ull);
  p.Flags(0);   // fli never sets a flag
  p.FlagsClear();

  // ---- fminm / fmaxm: canonical NaN when *either* input is NaN ----
  p.I(Flw(15, 9, 0x00), "flw f15, 1.0", 15, 0xFFFFFFFF3F800000ull);
  p.I(Flw(16, 9, 0x04), "flw f16, 2.0", 16, 0xFFFFFFFF40000000ull);
  p.I(Flw(17, 9, 0x08), "flw f17, +0", 17, 0xFFFFFFFF00000000ull);
  p.I(Flw(18, 9, 0x0C), "flw f18, -0", 18, 0xFFFFFFFF80000000ull);
  p.I(Flw(19, 9, 0x10), "flw f19, qNaN", 19, 0xFFFFFFFF7FC00000ull);
  p.I(Flw(20, 9, 0x14), "flw f20, sNaN", 20, 0xFFFFFFFF7F800001ull);
  p.FlagsClear();
  p.I(FminmS(21, 15, 16), "fminm.s f21, 1.0, 2.0", 21, 0xFFFFFFFF3F800000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FmaxmS(22, 15, 16), "fmaxm.s f22, 1.0, 2.0", 22, 0xFFFFFFFF40000000ull);
  p.Flags(0);
  p.FlagsClear();
  // The difference from fmin/fmax: a NaN input gives the canonical NaN, not the
  // other operand.
  p.I(FminmS(23, 19, 15), "fminm.s f23, qNaN, 1.0", 23, 0xFFFFFFFF7FC00000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FmaxmS(24, 15, 19), "fmaxm.s f24, 1.0, qNaN", 24, 0xFFFFFFFF7FC00000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FminmS(25, 20, 15), "fminm.s f25, sNaN, 1.0", 25, 0xFFFFFFFF7FC00000ull);
  p.Flags(kFnv);
  p.FlagsClear();
  p.I(FmaxmS(26, 20, 15), "fmaxm.s f26, sNaN, 1.0", 26, 0xFFFFFFFF7FC00000ull);
  p.Flags(kFnv);
  p.FlagsClear();
  // The signed-zero rule is fmin/fmax's: min(+0,-0) = -0, max(+0,-0) = +0.
  p.I(FminmS(27, 17, 18), "fminm.s f27, +0, -0", 27, 0xFFFFFFFF80000000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FmaxmS(28, 17, 18), "fmaxm.s f28, +0, -0", 28, 0xFFFFFFFF00000000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(Fld(29, 9, 0x40), "fld f29, 1.0", 29, 0x3FF0000000000000ull);
  p.I(Fld(30, 9, 0x48), "fld f30, 2.0", 30, 0x4000000000000000ull);
  p.I(FminmD(31, 29, 30), "fminm.d f31, 1.0, 2.0", 31, 0x3FF0000000000000ull);
  p.I(FmaxmD(1, 29, 30), "fmaxm.d f1, 1.0, 2.0", 1, 0x4000000000000000ull);
  p.Flags(0);
  p.FlagsClear();

  // ---- fround / froundnx ----
  p.I(Flw(2, 9, 0x18), "flw f2, 1.5", 2, 0xFFFFFFFF3FC00000ull);
  p.I(Flw(3, 9, 0x1C), "flw f3, 2.5", 3, 0xFFFFFFFF40200000ull);
  p.I(Flw(4, 9, 0x20), "flw f4, -1.5", 4, 0xFFFFFFFFBFC00000ull);
  p.I(Flw(5, 9, 0x24), "flw f5, 1.25", 5, 0xFFFFFFFF3FA00000ull);
  p.I(Flw(6, 9, 0x28), "flw f6, +inf", 6, 0xFFFFFFFF7F800000ull);
  p.I(Flw(7, 9, 0x2C), "flw f7, 0.5", 7, 0xFFFFFFFF3F000000ull);
  p.FlagsClear();
  p.I(FroundS(8, 2, kRne), "fround.s f8, 1.5, rne", 8, 0xFFFFFFFF40000000ull);
  p.Flags(0);
  p.FlagsClear();
  // 2.5 is the RNE tie: 2.0 (even). RUP takes 3.0, the others 2.0.
  p.I(FroundS(9, 3, kRne), "fround.s f9, 2.5, rne", 9, 0xFFFFFFFF40000000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FroundS(10, 3, kRup), "fround.s f10, 2.5, rup", 10, 0xFFFFFFFF40400000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FroundS(11, 3, kRdn), "fround.s f11, 2.5, rdn", 11, 0xFFFFFFFF40000000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FroundS(12, 3, kRtz), "fround.s f12, 2.5, rtz", 12, 0xFFFFFFFF40000000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FroundS(13, 4, kRne), "fround.s f13, -1.5, rne", 13, 0xFFFFFFFFC0000000ull);
  p.Flags(0);
  p.FlagsClear();
  // fround never sets NX; froundnx does.
  p.I(FroundS(14, 5, kRne), "fround.s f14, 1.25, rne", 14, 0xFFFFFFFF3F800000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FroundnxS(15, 5, kRne), "froundnx.s f15, 1.25, rne", 15, 0xFFFFFFFF3F800000ull);
  p.Flags(kFnx);
  p.FlagsClear();
  p.I(FroundS(16, 7, kRne), "fround.s f16, 0.5, rne", 16, 0xFFFFFFFF00000000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FroundnxS(17, 7, kRup), "froundnx.s f17, 0.5, rup", 17, 0xFFFFFFFF3F800000ull);
  p.Flags(kFnx);
  p.FlagsClear();
  p.I(FroundS(18, 6, kRne), "fround.s f18, +inf", 18, 0xFFFFFFFF7F800000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FroundS(19, 19, kRne), "fround.s f19, qNaN", 19, 0xFFFFFFFF7FC00000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FroundS(20, 20, kRne), "fround.s f20, sNaN", 20, 0xFFFFFFFF7FC00000ull);
  p.Flags(kFnv);
  p.FlagsClear();
  p.I(Fld(21, 9, 0x50), "fld f21, 1.5", 21, 0x3FF8000000000000ull);
  p.I(FroundD(22, 21, kRne), "fround.d f22, 1.5, rne", 22, 0x4000000000000000ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FroundnxD(23, 21, kRne), "froundnx.d f23, 1.5, rne", 23, 0x4000000000000000ull);
  p.Flags(kFnx);
  p.FlagsClear();

  // ---- fcvtmod.w.d: RTZ, low 32 bits of the unbounded result ----
  p.I(Fld(24, 9, 0x58), "fld f24, 2^31", 24, 0x41E0000000000000ull);
  p.I(Fld(25, 9, 0x60), "fld f25, 2^32", 25, 0x41F0000000000000ull);
  p.I(Fld(26, 9, 0x68), "fld f26, -1.5", 26, 0xBFF8000000000000ull);
  p.I(Fld(27, 9, 0x50), "fld f27, 1.5", 27, 0x3FF8000000000000ull);
  p.I(Fld(28, 9, 0x78), "fld f28, qNaN", 28, 0x7FF8000000000000ull);
  p.I(Fld(29, 9, 0x80), "fld f29, +inf", 29, 0x7FF0000000000000ull);
  p.I(Fld(30, 9, 0x88), "fld f30, 2^31+1", 30, 0x41E0000000200000ull);
  p.FlagsClear();
  // 2^31 is out of the signed 32-bit range, so NV; the value is the low 32 bits
  // of the two's complement result (0x80000000), sign-extended -- NOT the
  // saturating 0x7FFFFFFF.
  p.I(FcvtmodWD(10, 24), "fcvtmod.w.d x10, 2^31", 10, 0xFFFFFFFF80000000ull);
  p.Flags(kFnv);
  p.FlagsClear();
  p.I(FcvtmodWD(11, 25), "fcvtmod.w.d x11, 2^32", 11, 0x0000000000000000ull);
  p.Flags(kFnv);
  p.FlagsClear();
  p.I(FcvtmodWD(12, 30), "fcvtmod.w.d x12, 2^31+1", 12, 0xFFFFFFFF80000001ull);
  p.Flags(kFnv);
  p.FlagsClear();
  p.I(FcvtmodWD(13, 26), "fcvtmod.w.d x13, -1.5", 13, 0xFFFFFFFFFFFFFFFFull);
  p.Flags(kFnx);
  p.FlagsClear();
  p.I(FcvtmodWD(14, 27), "fcvtmod.w.d x14, 1.5", 14, 0x0000000000000001ull);
  p.Flags(kFnx);
  p.FlagsClear();
  p.I(FcvtmodWD(15, 28), "fcvtmod.w.d x15, qNaN", 15, 0x0000000000000000ull);
  p.Flags(kFnv);
  p.FlagsClear();
  p.I(FcvtmodWD(16, 29), "fcvtmod.w.d x16, +inf", 16, 0x0000000000000000ull);
  p.Flags(kFnv);
  p.FlagsClear();

  // ---- fleq / fltq: quiet comparisons ----
  p.I(Flw(1, 9, 0x00), "flw f1, 1.0", 1, 0xFFFFFFFF3F800000ull);
  p.I(Flw(2, 9, 0x04), "flw f2, 2.0", 2, 0xFFFFFFFF40000000ull);
  p.I(Flw(3, 9, 0x10), "flw f3, qNaN", 3, 0xFFFFFFFF7FC00000ull);
  p.I(Flw(4, 9, 0x14), "flw f4, sNaN", 4, 0xFFFFFFFF7F800001ull);
  p.FlagsClear();
  p.I(FleqS(20, 1, 1), "fleq.s x20, 1.0, 1.0", 20, 1ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FltqS(21, 1, 1), "fltq.s x21, 1.0, 1.0", 21, 0ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FleqS(22, 1, 2), "fleq.s x22, 1.0, 2.0", 22, 1ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FleqS(23, 2, 1), "fleq.s x23, 2.0, 1.0", 23, 0ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FltqS(24, 1, 2), "fltq.s x24, 1.0, 2.0", 24, 1ull);
  p.Flags(0);
  p.FlagsClear();
  // The quiet rule: a quiet NaN gives 0 and NO invalid flag.
  p.I(FleqS(25, 3, 1), "fleq.s x25, qNaN, 1.0", 25, 0ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FltqS(26, 3, 1), "fltq.s x26, qNaN, 1.0", 26, 0ull);
  p.Flags(0);
  p.FlagsClear();
  p.I(FleqS(27, 1, 3), "fleq.s x27, 1.0, qNaN", 27, 0ull);
  p.Flags(0);
  p.FlagsClear();
  // A signalling NaN still sets NV.
  p.I(FltqS(28, 4, 1), "fltq.s x28, sNaN, 1.0", 28, 0ull);
  p.Flags(kFnv);
  p.FlagsClear();
  p.I(FleqS(29, 4, 1), "fleq.s x29, sNaN, 1.0", 29, 0ull);
  p.Flags(kFnv);
  p.FlagsClear();

  p.Ecall();

  c.program = p.insns;

  c.reserved = {
      // A reserved rounding mode on an rm-bearing Zfa form.
      {FroundS(1, 2, 5), "fround.s rm=101 (reserved rounding mode)"},
      {OpFp(0x20, 5, 6, 1, 2), "froundnx.s rm=110 (reserved rounding mode)"},
      // fcvtmod.w.d is RTZ-only: any other rm is reserved.
      {OpFp(0x61, 8, 0, 1, 2), "fcvtmod.w.d rm=000 (reserved)"},
      {OpFp(0x61, 8, 2, 1, 2), "fcvtmod.w.d rm=010 (reserved)"},
      // fli with rs2 != 1 is not fli.
      {OpFp(0x78, 2, 0, 1, 2), "fli.s rs2=2 (reserved)"},
      // fminm/fmaxm are funct3 010/011 only.
      {OpFp(0x14, 1, 4, 1, 2), "fminm.s funct3=100 (reserved)"},
      // fleq/fltq are funct3 100/101 only.
      {OpFp(0x50, 1, 6, 1, 2), "fleq.s funct3=110 (reserved)"},
      // fmvh.x.d and fmvp.d.x are RV32-only.
      {OpFp(0x71, 1, 0, 1, 2), "fmvh.x.d (RV32-only, reserved on RV64)"},
      {OpFp(0x59, 2, 0, 1, 2), "fmvp.d.x (RV32-only, reserved on RV64)"},
  };
  return c;
}

// ============================================================================
// Geometry, read out of the elaborated DUT
// ============================================================================
struct Geometry {
  uint32_t xlen = 0, clusters = 0, retire_width = 0, rob_entries = 0;
  uint32_t prf_tag_w = 0, int_gen_w = 0;
  uint32_t seq_w = 0;
  uint64_t reset_vector = 0;
};

Geometry ReadGeometry(Vmosaic_core_tb* dut) {
  Geometry g;
  g.xlen = dut->o_geom_xlen_o;
  g.clusters = dut->o_geom_clusters_o;
  g.retire_width = dut->o_geom_retire_width_o;
  g.rob_entries = dut->o_geom_rob_entries_o;
  g.prf_tag_w = dut->o_geom_prf_tag_w_o;
  g.int_gen_w = dut->o_geom_int_gen_w_o;
  g.seq_w = dut->o_geom_seq_w_o;
  g.reset_vector = dut->o_geom_reset_vector_o;
  return g;
}

template <typename Wide>
uint64_t PayloadLane(const Wide& wide, uint32_t lane) {
  return static_cast<uint64_t>(wide[lane * 2]) |
         (static_cast<uint64_t>(wide[lane * 2 + 1]) << 32);
}

// ============================================================================
// Instruction memory
// ============================================================================
class Imem {
 public:
  struct Request {
    uint64_t addr = 0;
    uint32_t id = 0;
    uint32_t epoch = 0;
    uint32_t word = 0;
    bool fault = false;
  };

  Imem(mosaic::MemoryModel* mem, int latency) : mem_(mem), latency_(latency) {}

  void Reset() {
    inflight_.clear();
    ready_.clear();
  }
  bool HasResponse() const { return !ready_.empty(); }
  const Request& Response() const { return ready_.front(); }
  uint64_t ResponseWord() const { return ready_.front().word; }
  bool ResponseFault() const { return ready_.front().fault; }

  void Accept(uint64_t addr, uint32_t id, uint32_t epoch) {
    Entry entry;
    entry.req.addr = addr;
    entry.req.id = id;
    entry.req.epoch = epoch;
    entry.left = latency_;
    inflight_.push_back(entry);
  }
  void PopResponse() { ready_.pop_front(); }

  void Advance() {
    for (size_t i = 0; i < inflight_.size();) {
      if (--inflight_[i].left == 0) {
        Request& reply = inflight_[i].req;
        reply.word = static_cast<uint32_t>(Word(reply.addr, &reply.fault));
        ready_.push_back(reply);
        inflight_.erase(inflight_.begin() + static_cast<long>(i));
      } else {
        ++i;
      }
    }
  }

  // The four bytes at `addr`, assembled from two aligned halfword reads: the
  // memory model refuses an unaligned four-byte read.
  uint64_t Word(uint64_t addr, bool* fault) {
    uint64_t lo = 0, hi = 0;
    *fault = mem_->Read(addr, 2, &lo) != mosaic::AccessStatus::kOk ||
             mem_->Read(addr + 2, 2, &hi) != mosaic::AccessStatus::kOk;
    return *fault ? 0 : (lo & 0xffffull) | ((hi & 0xffffull) << 16);
  }

 private:
  struct Entry {
    Request req;
    int left = 0;
  };
  mosaic::MemoryModel* mem_;
  int latency_;
  std::deque<Entry> inflight_;
  std::deque<Request> ready_;
};

// The bounded observation window.
constexpr int kFillerWords = 64;
constexpr int kResetCycles = 4;
constexpr int kDrainCycles = 64;
constexpr uint64_t kStallWindow = 2000;

// ============================================================================
// The driver
// ============================================================================
class Driver {
 public:
  Driver(Vmosaic_core_tb* dut, mosaic::ClockDriver* clk, mosaic::Reporter* reporter,
         const Geometry& g, mosaic::MemoryModel* mem, uint64_t window)
      : dut_(dut), clk_(clk), reporter_(reporter), g_(g), mem_(mem), imem_(mem, 1),
        dmem_(mem, 1), window_(window) {
    ret_mask_ = (g.retire_width >= 32) ? 0xffffffffu : ((1u << g.retire_width) - 1u);
    seq_mask_ = g.seq_w >= 64 ? ~0ull : ((1ull << g.seq_w) - 1ull);
  }

  void GeometryChecks() {
    Check("this case requires the RV64 instruction encodings",
          g_.xlen == 64, "XLEN=" + Dec(g_.xlen));
    Check("the program is encoded at the profile's reset vector",
          g_.reset_vector == 0x80000000ull,
          "reset vector=" + U64(g_.reset_vector));
    Check("the observation window fits the case's cycle budget",
          window_ <= 2000 && g_.retire_width >= 1, "window=" + Dec(window_));
  }

  void LoadProgram(const std::vector<Insn>& program) {
    uint64_t addr = g_.reset_vector;
    for (const Insn& insn : program) {
      WriteWord(addr, insn.word, insn.text);
      addr += 4;
    }
    addr = (addr + 3ull) & ~3ull;
    for (int i = 0; i < kFillerWords; i++) {
      WriteWord(addr + 4ull * static_cast<uint64_t>(i), kEcall, "ECALL filler");
    }
    LoadHandler();
  }

  void Preload(const std::vector<std::pair<uint64_t, uint8_t>>& data) {
    for (const auto& byte : data) {
      const mosaic::AccessStatus status = mem_->Write(byte.first, 1, byte.second);
      if (status != mosaic::AccessStatus::kOk) {
        Fail("the data preload could not be written",
             "address " + U64(byte.first) + ": " + mosaic::AccessStatusName(status));
      }
    }
  }

  void Reset(int cycles) {
    imem_.Reset();
    dmem_.Reset();
    for (int i = 0; i < cycles; i++) Cycle(true);
  }

  // Runs until the handler's TOHOST store (the frozen end-of-run signal). The
  // ECALL does not stop the machine and the exit protocol is exactly the
  // TOHOST write; nothing past it is sampled, so no quiescence or ROB-empty
  // observation is needed.
  void Run() {
    traps_.clear();
    while (!mem_->finished()) {
      Cycle(false);
      if (cycles_ >= window_) {
        Fail("the program never reached its exit protocol (TOHOST) within " +
                 Dec(window_) + " cycles",
             Diagnose() + " traps=" + Dec(traps_.size()));
      }
    }
  }

  // The trap stream: one record per `o_trap_valid_o` pulse, sampled in the
  // cycle the pulse is visible.
  struct TrapObs {
    uint64_t cause, tval, epc, target;
  };
  const std::vector<TrapObs>& traps() const { return traps_; }

  void DrainAndCheckStores(const std::vector<StoreCheck>& stores) {
    for (int i = 0; i < kDrainCycles; i++) Cycle(false);
    Check("the data port saw the stores", dmem_.accepted() >= stores.size(),
          "accepted=" + Dec(dmem_.accepted()) + " expected at least " +
              Dec(stores.size()));
    for (const StoreCheck& s : stores) {
      uint64_t got = 0;
      const mosaic::AccessStatus status = mem_->Read(s.addr, s.size, &got);
      Check(std::string(s.text) + " leaves the stored bytes in memory",
            status == mosaic::AccessStatus::kOk && got == s.data,
            "[" + U64(s.addr) + "]=" + U64(got) + " expected " + U64(s.data) +
                " (" + mosaic::AccessStatusName(status) + ")");
    }
  }

  void FinalChecks(const Case& c) {
    const size_t expected = c.program.size();
    // Every program instruction retires, in order, and every further retire
    // belongs to the handler (at kHandlerPc), never to the program text.
    Check("every program instruction retires, in order",
          retires_.size() >= expected,
          "retired=" + Dec(retires_.size()) + " expected=" + Dec(expected) +
              " -- " + Diagnose());

    uint64_t pc = g_.reset_vector;
    std::vector<uint64_t> pc_of(c.program.size(), 0);
    for (size_t i = 0; i < c.program.size(); i++) {
      pc_of[i] = pc;
      pc += 4;
    }
    for (size_t i = 0; i < expected && i < retires_.size(); i++) {
      const mosaic::RetireEvent& event = retires_.events()[i];
      const Insn& want = c.program[i];
      const uint64_t want_pc = pc_of[i];
      const std::string label = want.text + " (retire " + Dec(i) + ")";
      Check(label + " retires at its own PC", event.pc == want_pc,
            "pc=" + U64(event.pc) + " expected " + U64(want_pc));
      Check(label + (want.writes ? " writes a register" : " writes no register"),
            event.has_rd == want.writes,
            "has_rd=" + Dec(event.has_rd) + " expected " + Dec(want.writes));
      if (want.writes) {
        Check(label + " writes r" + Dec(want.rd),
              event.rd == static_cast<uint8_t>(want.rd),
              "rd=" + Dec(event.rd) + " expected " + Dec(want.rd));
        Check(label + " carries the ISA's value",
              event.rd_value == want.value,
              "r" + Dec(want.rd) + "=" + U64(event.rd_value) + " expected " +
                  U64(want.value));
      }
      if (want.is_trap) {
        // The precise-trap identity: the event retires AS a trap, carrying the
        // privilege spec's cause and tval, and writes no register.
        Check(label + " retires as the trap the ISA specifies",
              event.is_trap && !event.has_rd &&
                  event.cause == want.trap_cause &&
                  event.tval == want.trap_tval,
              "trap=" + Dec(event.is_trap) + " cause=" + U64(event.cause) +
                  " expected " + U64(want.trap_cause) + " tval=" +
                  U64(event.tval) + " expected " + U64(want.trap_tval));
      } else {
        Check(label + " is neither a trap nor a store",
              !event.is_trap && (event.is_store == want.is_store),
              "trap=" + Dec(event.is_trap) + " store=" + Dec(event.is_store) +
                  " expected store=" + Dec(want.is_store));
      }
    }
    for (size_t i = expected; i < retires_.size(); i++) {
      Check("retire " + Dec(i) + " belongs to the handler, not the program",
            retires_.events()[i].pc >= kHandlerPc,
            "pc=" + U64(retires_.events()[i].pc) + " handler=" +
                U64(kHandlerPc));
    }

    // The ECALL raised ecall-from-M: exactly one trap pulse, with the
    // privilege spec's cause, the ECALL's own PC as mepc, mtval 0, and the
    // handler (the installed Direct-mode mtvec) as the target.
    Check("the program took exactly one trap", traps_.size() == 1,
          "traps=" + Dec(traps_.size()) + " -- " + Diagnose());
    if (traps_.size() == 1) {
      const uint64_t ecall_pc = pc_of[expected - 1];
      Check("the trap is ecall-from-M at the ECALL's own PC",
            traps_[0].cause == kExcEcallM && traps_[0].epc == ecall_pc &&
                traps_[0].tval == 0 && traps_[0].target == kHandlerPc,
            "cause=" + U64(traps_[0].cause) + " epc=" + U64(traps_[0].epc) +
                " expected " + U64(ecall_pc) + " tval=" + U64(traps_[0].tval) +
                " target=" + U64(traps_[0].target) + " expected " +
                U64(kHandlerPc));
    }
    Check("the m-mode CSRs carry the ecall-from-M trap: mcause 11, mepc at "
          "the ECALL, mtval 0",
          dut_->o_csr_mcause_o == kExcEcallM &&
              dut_->o_csr_mepc_o == pc_of[expected - 1] &&
              dut_->o_csr_mtval_o == 0,
          "mcause=" + U64(dut_->o_csr_mcause_o) + " mepc=" +
              U64(dut_->o_csr_mepc_o) + " mtval=" + U64(dut_->o_csr_mtval_o));
    Check("the run ended through the exit protocol: TOHOST holds the pass code",
          mem_->finished() && mem_->passed() && mem_->exit_code() == 1,
          "finished=" + Dec(mem_->finished() ? 1 : 0) + " exit_code=" +
              U64(mem_->exit_code()));
    // The architectural fflags end clear because every flag observation is
    // followed by an explicit clear; the FP register state itself is pinned by
    // the per-instruction retire values above, not by power-on defaults.
    Check("the architectural fflags end clear (every check cleared them)",
          dut_->o_csr_fflags_o == 0,
          "fflags=" + Dec(dut_->o_csr_fflags_o));
    Check("the FP operations left mstatus.FS Dirty",
          (dut_->o_csr_mstatus_o & (3ull << 13)) == (3ull << 13),
          "mstatus=" + U64(dut_->o_csr_mstatus_o));

    phase1_retires_ = retires_.size();
    phase1_cycles_ = cycles_;
  }

  void RunReservedChecks(const std::vector<ReservedPhase>& phases) {
    for (const ReservedPhase& phase : phases) {
      // Each phase is its own run: a fresh MemoryModel (empty probe slots, a
      // clear exit state, no inherited TOHOST) driven by a fresh Driver, and a
      // fresh DUT reset, so the phase starts at the reset vector with reset
      // CSRs and cannot inherit the previous run's state.
      mosaic::MemoryModel fresh;
      Driver phase_driver(dut_, clk_, reporter_, g_, &fresh, window_);
      phase_driver.RunReservedPhase(phase);
      ++reserved_phases_;
    }
  }

  std::string Summary(const Case& c) const {
    return std::string("case=") + c.id + " retires=" + Dec(phase1_retires_) +
           " cycles=" + Dec(phase1_cycles_) + " reserved_phases=" +
           Dec(reserved_phases_) + " traps=" + Dec(traps().size());
  }

 private:
  void Cycle(bool rst) {
    dut_->rst = rst ? 1 : 0;
    dut_->imem_req_ready_i = rst ? 0 : 1;
    if (!rst && imem_.HasResponse()) {
      const Imem::Request& request = imem_.Response();
      dut_->imem_rsp_valid_i = 1;
      dut_->imem_rsp_rdata_i = static_cast<uint32_t>(imem_.ResponseWord());
      dut_->imem_rsp_fault_i = imem_.ResponseFault() ? 1 : 0;
      dut_->imem_rsp_id_i = request.id;
      dut_->imem_rsp_epoch_i = request.epoch;
      dut_->imem_rsp_len_i = 4;
    } else {
      dut_->imem_rsp_valid_i = 0;
      dut_->imem_rsp_rdata_i = 0;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = 0;
      dut_->imem_rsp_epoch_i = 0;
      dut_->imem_rsp_len_i = 0;
    }
    dut_->dmem_req_ready_i = rst ? 0 : 1;
    if (!rst && dmem_.HasResponse()) {
      const mosaic_ref::DataMem::Rsp& rsp = dmem_.CurrentResponse();
      dut_->dmem_rsp_valid_i = 1;
      dut_->dmem_rsp_rdata_i = rsp.rdata;
      dut_->dmem_rsp_fault_i = rsp.fault ? 1 : 0;
    } else {
      dut_->dmem_rsp_valid_i = 0;
      dut_->dmem_rsp_rdata_i = 0;
      dut_->dmem_rsp_fault_i = 0;
    }
    for (uint32_t c = 0; c < dut_->o_geom_clusters_o; c++) {
      dut_->arb_req_valid_i[c] = 0;
      dut_->arb_req_pc_i[c] = 0;
      dut_->arb_req_idx_i[c] = 0;
      dut_->arb_req_gen_i[c] = 0;
      dut_->arb_req_taken_i[c] = 0;
    }
    dut_->arb_head_valid_i = 0;
    dut_->arb_head_index_i = 0;
    dut_->arb_head_gen_i = 0;
    dut_->arb_head_occupied_i = 0;
    dut_->arb_head_retire_i = 0;

    dut_->eval();
    if (!rst) Observe();
    ModelStep(rst);
    Edge();
    ++cycles_;
  }

  void Edge() {
    dut_->clk = 1;
    dut_->eval();
    clk_->Tick();
    dut_->clk = 0;
    dut_->eval();
  }

  void ModelStep(bool rst) {
    if (bus_reset_.MayAccept(rst, dut_->imem_req_valid_o && dut_->imem_req_ready_i)) {
      imem_.Accept(dut_->imem_req_addr_o, static_cast<uint32_t>(dut_->imem_req_id_o),
                   static_cast<uint32_t>(dut_->imem_req_epoch_o));
    }
    if (bus_reset_.MayDeliver(rst) && dut_->imem_rsp_valid_i && dut_->imem_rsp_ready_o &&
        imem_.HasResponse()) {
      imem_.PopResponse();
    }
    imem_.Advance();

    if (bus_reset_.MayAccept(rst, dut_->dmem_req_valid_o && dut_->dmem_req_ready_i)) {
      mosaic_ref::DataMem::Request req;
      req.we = dut_->dmem_req_we_o != 0;
      req.addr = dut_->dmem_req_addr_o;
      req.size = static_cast<uint32_t>(dut_->dmem_req_size_o);
      req.wstrb = static_cast<uint32_t>(dut_->dmem_req_wstrb_o);
      req.wdata = dut_->dmem_req_wdata_o;
      dmem_.Accept(req, cycles_);
    }
    if (bus_reset_.MayDeliver(rst) && dut_->dmem_rsp_valid_i && dut_->dmem_rsp_ready_o &&
        dmem_.HasResponse()) {
      dmem_.PopResponse();
    }
    dmem_.Advance();
  }

  void Observe() {
    // The commit counter counts RETIRE only. The canonical event stream also
    // carries TRAP events -- the tap records them (and their cause/tval are
    // asserted on below), but they do not advance the counter -- so the
    // counter is compared against the non-trap tally, never against the tap's
    // raw size.
    Check("the retire counter equals the non-trap events published so far",
          dut_->o_commit_o == retire_only_,
          "counter=" + Dec(dut_->o_commit_o) + " retire=" + Dec(retire_only_) +
              " tap=" + Dec(retires_.size()));
    Check("ROB occupancy is within the ROB",
          dut_->o_rob_occupied_o <= g_.rob_entries,
          "occupied=" + Dec(dut_->o_rob_occupied_o));

    if (dut_->o_trap_valid_o != 0) {
      // One pulse per architectural trap entry: cause, tval, the faulting PC
      // and the Direct-mode vector the hart jumps to.
      TrapObs t;
      t.cause = dut_->o_trap_cause_o;
      t.tval = dut_->o_trap_tval_o;
      t.epc = dut_->o_trap_epc_o;
      t.target = dut_->o_trap_target_o;
      traps_.push_back(t);
    }

    const uint32_t mask = static_cast<uint32_t>(dut_->ev_valid_o) & ret_mask_;
    for (uint32_t lane = 0; lane < g_.retire_width && lane < 32; lane++) {
      if ((mask & (1u << lane)) == 0) continue;
      mosaic::RetireEvent event;
      event.hart = 0;
      event.seq = mosaic::PackedField(dut_->ev_seq_o, lane, g_.seq_w);
      event.pc = PayloadLane(dut_->ev_pc_o, lane);
      event.insn_len = static_cast<uint8_t>(
          mosaic::PackedField(dut_->ev_len_o, lane, 3));
      event.has_rd = mosaic::PackedField(dut_->ev_reg_we_o, lane, 1) != 0;
      event.rd = static_cast<uint8_t>(mosaic::PackedField(dut_->ev_rd_o, lane, 5));
      event.rd_value = PayloadLane(dut_->ev_value_o, lane);
      event.is_trap = mosaic::PackedField(dut_->ev_trap_o, lane, 1) != 0;
      event.cause = PayloadLane(dut_->ev_trap_cause_o, lane);
      event.tval = PayloadLane(dut_->ev_trap_tval_o, lane);
      event.is_store = mosaic::PackedField(dut_->ev_store_o, lane, 1) != 0;
      Check("the architectural event sequence is contiguous",
            event.seq == (retires_.size() & seq_mask_),
            "seq=" + Dec(event.seq) + " event=" + Dec(retires_.size()));
      retires_.Record(event);
      if (!event.is_trap) ++retire_only_;
    }

    const bool progressed = dut_->o_commit_o != last_commit_ ||
                            dut_->o_wb_pub_valid_o != 0 ||
                            dut_->o_dbg_alloc_ctr_o != last_alloc_;
    last_commit_ = dut_->o_commit_o;
    last_alloc_ = dut_->o_dbg_alloc_ctr_o;
    if (progressed) last_progress_ = cycles_;
  }

  void RunReservedPhase(const ReservedPhase& phase) {
    retires_ = mosaic::EventTap();
    traps_.clear();
    cycles_ = 0;
    retire_only_ = 0;
    last_commit_ = 0;
    last_alloc_ = 0;
    last_progress_ = 0;
    // The phase is a fresh program on a fresh reset: the shared startup (FS <-
    // Initial with MPP preserved, so the trap is attributable to the encoding,
    // not to an FS=Off refusal; mtvec <- the handler; the probe pointer), a
    // defined preseed of the fault destination f1, the reserved encoding, and
    // ECALL filler everywhere after it. The preseed gives any wrong-path write
    // to f1 a defined prior value, and the filler is rewritten rather than
    // assumed, so a mutant that legalises the reserved encoding executes it
    // and publishes an extra non-trap write before the filler's ECALL -- a
    // failed event check, not a silent pass.
    uint64_t addr = g_.reset_vector;
    auto put = [&](uint32_t word) {
      WriteWord(addr, word, "reserved phase image");
      addr += 4;
    };
    for (const Insn& in : StartupWords()) put(in.word);
    put(FliS(1, 16));  // the preseed: f1 <- FLI 1.0, a defined fault destination
    const uint64_t reserved_pc = addr;
    put(phase.word);
    for (int i = 0; i < kFillerWords; i++) put(kEcall);
    LoadHandler();
    Reset(kResetCycles);
    while (!mem_->finished()) {
      Cycle(false);
      if (cycles_ >= window_) {
        Fail("the reserved encoding never reached its exit protocol within " +
                 Dec(window_) + " cycles",
             std::string(phase.name) + ": " + Diagnose() + " traps=" + Dec(traps_.size()));
      }
    }

    const std::string op = phase.name;
    // Two traps: the reserved encoding as illegal-instruction, then the ECALL
    // filler the handler's recovery resumed into.
    Check(op + " takes exactly two traps (the refusal, then the post-recovery "
          "ECALL)",
          traps_.size() == 2, "traps=" + Dec(traps_.size()) + " -- " + Diagnose());
    if (traps_.size() == 2) {
      Check(op + " is refused as illegal-instruction (cause 2) at its own PC, "
            "with its instruction bits in mtval, vectored to the handler",
            traps_[0].cause == kExcIllegal && traps_[0].epc == reserved_pc &&
                traps_[0].tval == phase.word && traps_[0].target == kHandlerPc,
            "cause=" + U64(traps_[0].cause) + " epc=" + U64(traps_[0].epc) +
                " expected " + U64(reserved_pc) + " tval=" +
                U64(traps_[0].tval) + " expected " + U64(phase.word) +
                " target=" + U64(traps_[0].target));
      Check(op + " recovers precisely: the resume lands on the next "
            "instruction and its ECALL raises ecall-from-M",
            traps_[1].cause == kExcEcallM && traps_[1].epc == reserved_pc + 4 &&
                traps_[1].tval == 0,
            "cause=" + U64(traps_[1].cause) + " epc=" + U64(traps_[1].epc) +
                " expected " + U64(reserved_pc + 4) + " tval=" +
                U64(traps_[1].tval));
    }

    // The phase's own event stream, against a literal expectation: the
    // preseed retires normally with the defined FLI value; the reserved
    // encoding retires AS a trap (cause 2, its own bits in tval) with no
    // register write; the recovered ECALL retires AS a trap likewise.
    struct WantEv {
      uint64_t pc;
      bool writes;
      uint64_t value;
      bool is_trap;
      uint64_t cause;
      uint64_t tval;
    };
    // fli.s f1, 1.0, NaN-boxed in the 64-bit FP register.
    constexpr uint64_t kPreseedValue = 0xFFFFFFFF3F800000ull;
    const WantEv want_ev[3] = {
        {reserved_pc - 4, true, kPreseedValue, false, 0, 0},
        {reserved_pc, false, 0, true, kExcIllegal, phase.word},
        {reserved_pc + 4, false, 0, true, kExcEcallM, 0},
    };
    const mosaic::RetireEvent* phase_events[3] = {};
    size_t phase_count = 0;
    for (const mosaic::RetireEvent& event : retires_.events()) {
      if (event.pc < reserved_pc - 4 || event.pc >= kHandlerPc) continue;
      if (phase_count < 3) phase_events[phase_count] = &event;
      ++phase_count;
    }
    Check(op + " publishes exactly its three non-handler phase events (the "
          "preseed, the refusal, the recovered ECALL)",
          phase_count == 3, "events=" + Dec(phase_count) + " -- " + Diagnose());
    for (size_t i = 0; i < 3; i++) {
      const mosaic::RetireEvent& event = *phase_events[i];
      const WantEv& w = want_ev[i];
      const std::string label = op + ": event " + Dec(i);
      Check(label + " retires at its own PC", event.pc == w.pc,
            "pc=" + U64(event.pc) + " expected " + U64(w.pc));
      Check(label + (w.writes ? " writes the preseed destination"
                              : " writes no register"),
            event.has_rd == w.writes,
            "has_rd=" + Dec(event.has_rd) + " expected " + Dec(w.writes));
      if (w.writes) {
        Check(label + " carries the defined preseed value (f1 <- 1.0)",
              event.rd == 1 && event.rd_value == w.value,
              "r" + Dec(event.rd) + "=" + U64(event.rd_value) + " expected " +
                  U64(w.value));
      }
      if (w.is_trap) {
        Check(label + " retires as its trap with the original cause/tval and "
              "no effect on the registers",
              event.is_trap && !event.has_rd &&
                  event.cause == w.cause && event.tval == w.tval,
              "trap=" + Dec(event.is_trap) + " cause=" + U64(event.cause) +
                  " expected " + U64(w.cause) + " tval=" + U64(event.tval) +
                  " expected " + U64(w.tval));
      } else {
        Check(label + " is neither a trap nor a store",
              !event.is_trap && !event.is_store,
              "trap=" + Dec(event.is_trap) + " store=" + Dec(event.is_store));
      }
    }

    // The handler's own record of both entries, read back from RAM.
    struct Entry { uint64_t cause, epc, tval; };
    const Entry want[2] = {{kExcIllegal, reserved_pc, phase.word},
                           {kExcEcallM, reserved_pc + 4, 0}};
    for (int e = 0; e < 2; e++) {
      uint64_t cause = 0, epc = 0, tval = 0;
      mem_->Read(kSlotBase + 24ull * e, 8, &cause);
      mem_->Read(kSlotBase + 24ull * e + 8, 8, &epc);
      mem_->Read(kSlotBase + 24ull * e + 16, 8, &tval);
      Check(op + ": handler probe entry " + Dec(e) + " records mcause/mepc/mtval",
            cause == want[e].cause && epc == want[e].epc && tval == want[e].tval,
            "mcause=" + U64(cause) + " mepc=" + U64(epc) + " mtval=" +
                U64(tval) + " expected {" + U64(want[e].cause) + ", " +
                U64(want[e].epc) + ", " + U64(want[e].tval) + "}");
    }
    Check(op + " ends through the exit protocol: TOHOST holds the pass code",
          mem_->finished() && mem_->passed() && mem_->exit_code() == 1,
          "finished=" + Dec(mem_->finished() ? 1 : 0) + " exit_code=" +
              U64(mem_->exit_code()));
    Check(op + ": the m-mode CSRs carry the final (ecall) trap",
          dut_->o_csr_mcause_o == kExcEcallM &&
              dut_->o_csr_mepc_o == reserved_pc + 4 &&
              dut_->o_csr_mtval_o == 0,
          "mcause=" + U64(dut_->o_csr_mcause_o) + " mepc=" +
              U64(dut_->o_csr_mepc_o) + " mtval=" + U64(dut_->o_csr_mtval_o));
  }

  // The handler image, written wherever a program (or phase) needs it.
  void LoadHandler() {
    const std::vector<uint32_t> words = HandlerWords();
    for (size_t i = 0; i < words.size(); i++) {
      WriteWord(kHandlerPc + 4ull * static_cast<uint64_t>(i), words[i],
                "trap handler");
    }
  }

  std::string Diagnose() const {
    return "ROB head pc=" + U64(dut_->o_dbg_head_pc_o) +
           " head_rd=r" + Dec(dut_->o_dbg_desc_rd_o[0]) +
           " retired=" + Dec(dut_->o_commit_o) +
           " allocated=" + Dec(dut_->o_dbg_alloc_ctr_o) +
           " inserted=" + Dec(dut_->o_dbg_ins_ctr_o) +
           " occupied=" + Dec(dut_->o_rob_occupied_o) +
           " illegal=" + Dec(dut_->o_illegal_o) +
           " traps=" + Dec(traps_.size()) +
           " last_progress=cycle " + Dec(last_progress_);
  }

  void Check(const std::string& what, bool ok, const std::string& detail) {
    reporter_->Check(ok, what + (ok ? "" : " -- " + detail));
    if (!ok) Fail(what, detail);
  }

  void WriteWord(uint64_t addr, uint32_t word, const std::string& what) {
    const mosaic::AccessStatus status = mem_->Write(addr, 4, word);
    if (status != mosaic::AccessStatus::kOk) {
      Fail("the " + what + " image could not be written",
           "address " + U64(addr) + ": " + mosaic::AccessStatusName(status));
    }
  }

  Vmosaic_core_tb* dut_;
  mosaic::ClockDriver* clk_;
  mosaic::Reporter* reporter_;
  Geometry g_;
  mosaic::MemoryModel* mem_;
  Imem imem_;
  mosaic_ref::DataMem dmem_;
  mosaic::BusResetGate bus_reset_;
  uint64_t window_;

  uint32_t ret_mask_ = 0;
  uint64_t seq_mask_ = 0;
  uint64_t cycles_ = 0;
  mosaic::EventTap retires_;
  uint64_t retire_only_ = 0;  // the tap's non-trap events: what o_commit_o counts
  std::vector<TrapObs> traps_;
  uint64_t last_commit_ = 0;
  uint64_t last_alloc_ = 0;
  uint64_t last_progress_ = 0;
  size_t phase1_retires_ = 0;
  uint64_t phase1_cycles_ = 0;
  uint32_t reserved_phases_ = 0;
};

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  Case c;
  if (options.case_id == "core.zfhmin_program") {
    c = BuildZfhmin();
  } else if (options.case_id == "core.zfa_program") {
    c = BuildZfa();
  } else {
    std::fprintf(stderr, "unknown case %s\n", options.case_id.c_str());
    return mosaic::kExitUsage;
  }

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  mosaic::ClockDriver clk;
  mosaic::MemoryModel memory;
  Vmosaic_core_tb dut;

  std::string detail;
  bool passed = true;
  try {
    dut.clk = 0;
    dut.rst = 0;
    dut.eval();
    const Geometry geometry = ReadGeometry(&dut);

    Driver driver(&dut, &clk, &reporter, geometry, &memory, kStallWindow);
    driver.GeometryChecks();
    driver.Preload(c.data);
    driver.LoadProgram(c.program);
    driver.Reset(kResetCycles);
    driver.Run();
    driver.FinalChecks(c);
    driver.DrainAndCheckStores(c.stores);
    driver.RunReservedChecks(c.reserved);
    detail = driver.Summary(c);
  } catch (const Failure& f) {
    reporter.Mismatch(f.what, "the I-093 floating-point scalar group executes "
                              "through the core",
                      "the machine stalled or produced the wrong value");
    passed = false;
    detail = "contract violated: " + f.what;
  }

  dut.final();
  reporter.Check(passed, "no contract violation");
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
