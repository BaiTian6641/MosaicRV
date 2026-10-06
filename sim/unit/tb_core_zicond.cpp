// ============================================================================
// tb_core_zicond.cpp -- CASE=core.zicond_program, work package I-093.
//
// The DUT is the integrated p0/p1 core, the same top CASE=core.unwritten_reg_read
// and CASE=core.mem_program drive: fetch -> decode buffer -> dispatch -> two
// clusters -> writeback arbiter -> ROB -> in-order retire -> commit to rename.
//
// ------------------------------------------------------------ what it covers
//
// Zicond (`czero.eqz` / `czero.nez`, `funct7` 0000111 on OP, `funct3` 101/111)
// is decoded in the core's front end (the decoder's reserved-encoding case pins
// the funct7 illegal) and executed as an ordinary ALU operation by the cluster
// ALU. This case executes both instructions through the *whole* machine, so it
// exercises, at once:
//
//   * the decode overlay, in whatever decode width the profile builds
//     (`MOSAIC_DECODE_WIDTH` is 1 at p0 and 2 at p1), because the overlay lives
//     inside the per-lane generate loop;
//   * the ALU operation, both outcomes of the condition, against an expectation
//     written from the ISA text;
//   * the register-writeback path: two later `add` instructions consume the
//     czero results as operands, so a result that never reached the physical
//     register file (or a wakeup that never arrived) shows up as a stalled
//     machine or a wrong consumer value;
//   * `rd = x0`: two of the czero instructions name x0, so the hardwired-zero
//     path must discard their results. The case checks both that their retire
//     events carry no register write and that x0's tag is never marked written;
//   * `rs1 == rs2`, where eqz and nez disagree, so an implementation that swapped
//     the condition or the operands is caught;
//   * an rs2 whose low 32 bits are zero but whose 64-bit value is not: the
//     program materialises 0x1_0000_0000 in x20 and conditions both
//     instructions on it, so a condition that looks only at the low word is
//     caught here as well as in `alu.boundaries`.
//
// ------------------------------------------------------------- the program
//
// Hand-encoded into the memory model; nothing under tests/programs/ is touched.
// RV64 LUI sign-extends its 32-bit result, so the 0x8000_0000-based RAM
// pointers (the handler, the probe slot) are formed by the ADDI 1 / SLLI 31
// pattern, and the mtvec write names its actual source register -- a
// `csrrw x0, mtvec, x0` would write zero, not the handler. The program ends in
// an ECALL, which raises the standard ecall-from-M exception (cause 11) into
// that handler -- no artificial STOP. The handler records mcause/mepc/mtval
// (and the x5 sentinel the reserved phases check) into a RAM probe slot,
// writes TOHOST <- 1 -- the frozen end-of-run signal -- and parks in
// `jal x0, 0`. The ECALL's own "retirement" is the event stream's trap entry:
// it carries cause/epc/tval and no register write, and the commit counter --
// which counts retirements only -- does not move for it. The driver runs the
// machine until TOHOST is written, drains a few cycles in which the park `jal`
// retires, then samples the trap stream (`o_trap_valid_o` with
// cause/epc/tval/target), the event stream, the m-mode CSRs, and the probe
// slot. The seventeen body instructions before it must retire in order,
// instruction by instruction.
//
// ------------------------------------------------- the reserved phases
//
// The illegal half of the decode rule: funct7 0000111 with any funct3 other
// than 101 (eqz) or 111 (nez) is reserved and must raise a precise
// illegal-instruction trap (cause 2), not execute as a czero with a default
// operation. Each phase installs the handler, leaves a sentinel in x5 (the
// destination the reserved encodings name), places one reserved encoding in
// the program, and requires: the cause-2 trap at the encoding's own PC with
// the instruction bits in mtval, no register write on the trap event, the x5
// sentinel untouched in the handler's probe record, and -- by the handler's
// `mret` -- exact recovery: the following ECALL filler raises ecall-from-M
// and the handler exits through TOHOST with both entries recorded. Each phase
// runs on fresh memory with its own exit state, so its TOHOST write is its
// own and no earlier phase's run is still pending.
//
//   addi    x6, x0, 0          # x6 = 0  (condition "equal to zero")
//   addi    x7, x0, 5          # x7 = 5  (the value being selected)
//   addi    x10, x0, 1         # x10 = 1 (condition "not equal to zero")
//   czero.eqz x5, x7, x6       # rs2 == 0 -> 0
//   czero.nez x8, x7, x6       # rs2 == 0 -> rs1  -> 5
//   czero.eqz x11, x7, x10     # rs2 != 0 -> rs1  -> 5
//   czero.nez x12, x7, x10     # rs2 != 0 -> 0
//   czero.eqz x0, x7, x10      # rd = x0: must be discarded
//   czero.nez x0, x7, x6       # rd = x0: must be discarded
//   czero.eqz x13, x11, x11    # rs1 == rs2 == 5 -> rs1 -> 5
//   czero.nez x15, x11, x11    # rs1 == rs2 == 5 -> 0
//   addi    x20, x0, 1         # x20 = 1
//   slli    x20, x20, 32       # x20 = 0x1_0000_0000: low word zero, value not
//   czero.eqz x21, x7, x20     # rs2 != 0 over 64 bits -> rs1 -> 5
//   czero.nez x22, x7, x20     # rs2 != 0 over 64 bits -> 0
//   add     x16, x5, x8        # consumes both czero results -> 0 + 5 = 5
//   add     x17, x12, x11      # consumes both czero results -> 0 + 5 = 5
//   ecall
//
// ------------------------------------------------------------ what it checks
//
//   1. the seventeen instructions retire, in program order, with the ISA's
//      values, the two x0 destinations carrying no register write;
//   2. the machine's retire counter counts exactly the committed retire
//      events: the ECALL's trap event is published on the event stream with
//      cause/mtval/no-write, but it is not a retirement -- it moves neither
//      the counter nor this case's own retire count;
//   3. the two consumers retire with the value that is only reachable if both
//      czero results reached them through the register-writeback path;
//   4. the program exits through the handler: the ECALL raises ecall-from-M
//      (cause 11) into the installed mtvec -- one trap pulse with
//      cause/epc/tval/target, the same identity on the stream's trap event,
//      no illegal decode and no memory fault -- and the handler records the
//      trap, writes TOHOST <- 1 and parks in `jal x0, 0`;
//   5. the reserved neighbours trap: a second phase, one run per reserved
//      funct3 (000, 001, 010, 011, 100, 110) under Zicond's funct7 0000111,
//      requires the precise illegal-instruction trap (cause 2, mepc at the
//      encoding, mtval = the instruction bits, no destination write, x5
//      untouched) followed by the handler's recovery into the ECALL filler
//      -- so the decode predicate is "funct7 matches AND funct3 is 101 or
//      111", not "funct7 matches".
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <deque>
#include <string>
#include <vector>

#include "Vmosaic_core_tb.h"
#include "event_tap.h"
#include "mem_ref.h"
#include "memory_model.h"
#include "sim_common.h"

namespace {

// ------------------------------------------------------------------ failure
// Thrown on the first failed check, so the report names one defect at one cycle
// instead of a thousand consequences of it.
struct Failure {
  std::string what;
};

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw Failure{where + ": " + detail};
}

std::string U64(uint64_t value) { return mosaic::Hex(value); }
std::string Dec(uint64_t value) { return std::to_string(value); }

// ============================================================================
// The program (CASE=core.zicond_program)
// ============================================================================
// The seventeen-instruction body. The prologue and the terminating ECALL are
// added around it (see BuildProgram).
const uint32_t kBody[] = {
    0x00000313u,  // addi     x6,  x0, 0
    0x00500393u,  // addi     x7,  x0, 5
    0x00100513u,  // addi     x10, x0, 1
    0x0E63D2B3u,  // czero.eqz x5,  x7,  x6
    0x0E63F433u,  // czero.nez x8,  x7,  x6
    0x0EA3D5B3u,  // czero.eqz x11, x7,  x10
    0x0EA3F633u,  // czero.nez x12, x7,  x10
    0x0EA3D033u,  // czero.eqz x0,  x7,  x10
    0x0E63F033u,  // czero.nez x0,  x7,  x6
    0x0EB5D6B3u,  // czero.eqz x13, x11, x11
    0x0EB5F7B3u,  // czero.nez x15, x11, x11
    0x00100A13u,  // addi     x20, x0, 1
    0x020A1A13u,  // slli     x20, x20, 32
    0x0F43DAB3u,  // czero.eqz x21, x7,  x20
    0x0F43FB33u,  // czero.nez x22, x7,  x20
    0x00828833u,  // add      x16, x5,  x8
    0x00B608B3u,  // add      x17, x12, x11
};
constexpr int kBodyWords = static_cast<int>(sizeof(kBody) / sizeof(kBody[0]));
constexpr uint32_t kEcallWord = 0x00000073u;
constexpr uint32_t kMretWord  = 0x30200073u;
constexpr uint32_t kParkWord  = 0x0000006Fu;  // jal x0, 0: the legal self-park
// ECALL for every word past the program, so a fetch that runs off the end of
// the program (or the handler's recovery) lands on a real ECALL -- it traps
// into the handler rather than decoding garbage. The window is generous
// because the front end keeps fetching while traps work their way through;
// this covers the deepest window of this program.
constexpr int kFillerWords = 64;

// The handler protocol's addresses (the reset vector is pinned by
// GeometryChecks, so these are constants), and the CSRs the handler reads.
constexpr uint64_t kHandlerPc = 0x80000400ull;
constexpr uint64_t kSlotBase  = 0x80000600ull;
constexpr uint32_t kCsrMtvec  = 0x305;
constexpr uint32_t kCsrMepc   = 0x341;
constexpr uint32_t kCsrMcause = 0x342;
constexpr uint32_t kCsrMtval  = 0x343;
constexpr uint64_t kExcIllegal = 2;
constexpr uint64_t kExcEcallM  = 11;

// ------------------------------------------------------------------ encoders
uint32_t EncAddi(uint32_t rd, uint32_t rs1, int32_t imm12) {
  return 0x13u | (rd << 7) | (rs1 << 15) |
         ((static_cast<uint32_t>(imm12) & 0xFFFu) << 20);
}
uint32_t EncAndi(uint32_t rd, uint32_t rs1, int32_t imm12) {
  return 0x13u | (rd << 7) | (7u << 12) | (rs1 << 15) |
         ((static_cast<uint32_t>(imm12) & 0xFFFu) << 20);
}
uint32_t EncSlli(uint32_t rd, uint32_t rs1, uint32_t shamt) {
  return 0x13u | (rd << 7) | (1u << 12) | (rs1 << 15) |
         ((shamt & 0x3Fu) << 20);
}
uint32_t EncSrli(uint32_t rd, uint32_t rs1, uint32_t shamt) {
  return 0x13u | (rd << 7) | (5u << 12) | (rs1 << 15) |
         ((shamt & 0x3Fu) << 20);
}
uint32_t EncLui(uint32_t rd, uint32_t imm20) {
  return 0x37u | (rd << 7) | ((imm20 & 0xFFFFFu) << 12);
}
uint32_t EncCsrr(uint32_t rd, uint32_t csr) {   // csrrs rd, csr, x0
  return 0x73u | (rd << 7) | (2u << 12) | (csr << 20);
}
uint32_t EncCsrrw(uint32_t rd, uint32_t csr, uint32_t rs1) {
  return 0x73u | (rd << 7) | (1u << 12) | (rs1 << 15) | (csr << 20);
}
uint32_t EncSd(uint32_t rs2, uint32_t rs1, int32_t off) {
  const uint32_t u = static_cast<uint32_t>(off) & 0xFFFu;
  return 0x23u | (3u << 12) | (rs1 << 15) | (rs2 << 20) |
         ((u >> 5) << 25) | ((u & 0x1Fu) << 7);
}
uint32_t EncBne(uint32_t rs1, uint32_t rs2, int32_t off) {
  const uint32_t o = static_cast<uint32_t>(off) & 0x1FFFu;
  return 0x63u | (1u << 12) | (rs1 << 15) | (rs2 << 20) |
         (((o >> 5) & 0x3Fu) << 25) | (((o >> 12) & 1u) << 31) |
         (((o >> 1) & 0xFu) << 8);
}
uint32_t EncJal(uint32_t rd, int32_t off) {
  const uint32_t o = static_cast<uint32_t>(off) & 0x1FFFFFu;
  return 0x6Fu | (rd << 7) | (((o >> 12) & 0xFFu) << 12) |
         (((o >> 11) & 1u) << 20) | (((o >> 1) & 0x3FFu) << 21) |
         (((o >> 20) & 1u) << 31);
}

// The Zicond encoding with the funct3 taken as a parameter, so the reserved
// neighbours can be driven through the same encoder as the two legal forms.
constexpr uint32_t CzeroWord(uint32_t funct3, uint32_t rd, uint32_t rs1, uint32_t rs2) {
  return (0x07u << 25) | (rs2 << 20) | (rs1 << 15) | (funct3 << 12) | (rd << 7) | 0x33u;
}

// One expected retirement. `has_rd` is false exactly for the instructions
// whose destination is x0, and for the trap events (an ECALL, or a reserved
// encoding's refusal), which write nothing.
struct Expect {
  uint32_t word;
  uint64_t pc_offset;
  uint32_t rd;
  bool has_rd;
  uint64_t value;
  bool is_trap = false;
  uint64_t trap_cause = 0;
  uint64_t trap_tval = 0;
};

// The full program: the startup prologue (Direct-mode handler in mtvec, the
// handler's probe pointer), the seventeen-instruction body, and the
// terminating ECALL, whose ecall-from-M trap is the architectural exit.
// RV64 LUI sign-extends, so both 0x8000_0000-based pointers are formed by
// ADDI 1 / SLLI 31 and an offset; mtvec's write names x28, its actual source.
std::vector<Expect> BuildProgram() {
  std::vector<Expect> p;
  p.push_back({EncAddi(28, 0, 1), 0x00, 28, true, 1});
  p.push_back({EncSlli(28, 28, 31), 0x04, 28, true, 0x80000000ull});
  p.push_back({EncAddi(28, 28, 0x400), 0x08, 28, true, kHandlerPc});
  p.push_back({EncCsrrw(0, kCsrMtvec, 28), 0x0C, 0, false, 0});  // mtvec <- x28
  p.push_back({EncAddi(25, 28, 0x200), 0x10, 25, true, kSlotBase});
  // The architectural results the ISA gives, instruction by instruction.
  // Written from the ISA text, not from the DUT.
  static const Expect kBodyExpect[kBodyWords] = {
      {0, 0x14, 6, true, 0},             // addi x6, x0, 0
      {0, 0x18, 7, true, 5},             // addi x7, x0, 5
      {0, 0x1C, 10, true, 1},            // addi x10, x0, 1
      {0, 0x20, 5, true, 0},             // czero.eqz x5, x7, x6   (rs2 == 0)
      {0, 0x24, 8, true, 5},             // czero.nez x8, x7, x6   (rs2 == 0 -> rs1)
      {0, 0x28, 11, true, 5},            // czero.eqz x11, x7, x10 (rs2 != 0 -> rs1)
      {0, 0x2C, 12, true, 0},            // czero.nez x12, x7, x10 (rs2 != 0 -> 0)
      {0, 0x30, 0, false, 0},            // czero.eqz x0, x7, x10  (discarded)
      {0, 0x34, 0, false, 0},            // czero.nez x0, x7, x6   (discarded)
      {0, 0x38, 13, true, 5},            // czero.eqz x13, x11, x11 (rs1 == rs2 != 0)
      {0, 0x3C, 15, true, 0},            // czero.nez x15, x11, x11 (rs1 == rs2 != 0)
      {0, 0x40, 20, true, 1},            // addi x20, x0, 1
      {0, 0x44, 20, true, 0x100000000ull},  // slli x20, x20, 32
      {0, 0x48, 21, true, 5},            // czero.eqz x21, x7, x20 (rs2 = 1<<32 nonzero)
      {0, 0x4C, 22, true, 0},            // czero.nez x22, x7, x20 (rs2 = 1<<32 nonzero)
      {0, 0x50, 16, true, 5},            // add x16, x5, x8
      {0, 0x54, 17, true, 5},            // add x17, x12, x11
  };
  for (int i = 0; i < kBodyWords; i++) {
    Expect e = kBodyExpect[i];
    e.word = kBody[i];
    p.push_back(e);
  }
  Expect ecall{};
  ecall.word = kEcallWord;
  ecall.pc_offset = 0x58;
  ecall.rd = 0;
  ecall.has_rd = false;
  ecall.is_trap = true;
  ecall.trap_cause = kExcEcallM;   // ecall-from-M
  ecall.trap_tval = 0;
  p.push_back(ecall);
  return p;
}
// The bounded observation window. A correct run retires the whole program in a
// few tens of cycles; the window is only reached if the machine stops making
// progress, and the case must say so rather than sit until --max-cycles.
constexpr uint64_t kStallWindow = 2000;
constexpr int kResetCycles = 4;
// After the exit store lands (finished() flips), this many cycles let the
// handler's park `jal` retire, so the run ends inside its own park rather
// than mid-handler. Nothing retired in the window is part of the contract.
constexpr int kDrainCycles = 8;

// ============================================================================
// Geometry, read out of the elaborated DUT (never re-derived)
// ============================================================================
struct Geometry {
  uint32_t xlen = 0, clusters = 0, retire_width = 0, rob_entries = 0;
  uint32_t prf_entries = 0, prf_tag_w = 0, int_gen_w = 0;
  uint32_t seq_w = 0;
  uint64_t reset_vector = 0;
};

Geometry ReadGeometry(Vmosaic_core_tb* dut) {
  Geometry g;
  g.xlen = dut->o_geom_xlen_o;
  g.clusters = dut->o_geom_clusters_o;
  g.retire_width = dut->o_geom_retire_width_o;
  g.rob_entries = dut->o_geom_rob_entries_o;
  g.prf_entries = dut->o_geom_prf_entries_o;
  g.prf_tag_w = dut->o_geom_prf_tag_w_o;
  g.int_gen_w = dut->o_geom_int_gen_w_o;
  g.seq_w = dut->o_geom_seq_w_o;
  g.reset_vector = dut->o_geom_reset_vector_o;
  return g;
}

// ============================================================================
// Wide and packed port access
// ============================================================================
template <typename Wide>
uint64_t PayloadLane(const Wide& wide, uint32_t lane) {
  return static_cast<uint64_t>(wide[lane * 2]) |
         (static_cast<uint64_t>(wide[lane * 2 + 1]) << 32);
}


template <typename Wide>
uint64_t WideBits(const Wide& wide, unsigned lsb, unsigned width) {
  uint64_t out = 0;
  for (unsigned i = 0; i < width && i < 64; i++) {
    const unsigned bit = lsb + i;
    out |= static_cast<uint64_t>((wide[bit / 32] >> (bit % 32)) & 1u) << i;
  }
  return out;
}

// ============================================================================
// The instruction memory: the memory model, with a one-cycle handshake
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

// ============================================================================
// The driver
// ============================================================================
class Driver {
 public:
  Driver(Vmosaic_core_tb* dut, mosaic::ClockDriver* clk, mosaic::Reporter* reporter,
         const Geometry& g, uint64_t window)
      : dut_(dut), clk_(clk), reporter_(reporter), g_(g), imem_(&mem_, 1),
        dmem_(&mem_, 1), window_(window) {
    ret_mask_ = (g.retire_width >= 32) ? 0xffffffffu : ((1u << g.retire_width) - 1u);
  }

  // ------------------------------------------------------------- geometry
  void GeometryChecks(const std::vector<Expect>& program) {
    Check("this case requires the RV64 instruction encodings",
          g_.xlen == 64, "XLEN=" + Dec(g_.xlen));
    Check("the program is encoded at the profile's reset vector",
          g_.reset_vector == 0x80000000ull,
          "reset vector=" + U64(g_.reset_vector));
    Check("the program fits the ROB window",
          program.size() <= static_cast<size_t>(g_.rob_entries),
          "program instructions=" + Dec(program.size()) +
              " ROB entries=" + Dec(g_.rob_entries));
    Check("the observation window fits the case's cycle budget",
          window_ <= 2000 && g_.retire_width >= 1,
          "window=" + Dec(window_));
  }

  // ---------------------------------------------------------- program image
  void LoadProgram(const std::vector<Expect>& program) {
    for (size_t i = 0; i < program.size(); i++) {
      WriteWord(g_.reset_vector + 4ull * static_cast<uint64_t>(i),
                program[i].word, "program");
    }
    for (int i = 0; i < kFillerWords; i++) {
      const uint64_t addr =
          g_.reset_vector +
          4ull * static_cast<uint64_t>(program.size() + static_cast<size_t>(i));
      WriteWord(addr, kEcallWord, "ECALL filler");
    }
  }

  // The handler image at kHandlerPc: records {mcause, mepc, mtval, x5} as
  // four dwords at the probe pointer x25 (stride 32) and advances it; x5 is
  // the destination the reserved encodings name, so its recorded value proves
  // the refusal wrote nothing. An illegal-instruction trap (cause 2) is
  // recovered by advancing mepc past the faulting instruction and `mret`ing;
  // any other cause (the program's `ecall`) exits through TOHOST <- 1 and
  // parks in `jal x0, 0`. The TOHOST pointer 0x80001000 is formed by
  // LUI 0x80001 / SLLI 32 / SRLI 32 -- RV64 LUI sign-extends and the +0x1000
  // offset does not fit ADDI's signed 12-bit immediate, so the SRLI trims the
  // extended sign bits (the repo's existing hand-encoded sequence,
  // tb_core_compressed.cpp); the program's own pointers (offsets within
  // ADDI's range) use ADDI 1 / SLLI 31. x5's recorded value equals the
  // sentinel every phase installs, in both entries.
  void LoadHandler() {
    const std::vector<uint32_t> words = {
        EncCsrr(26, kCsrMcause),        // 0  x26 = mcause
        EncSd(26, 25, 0),               // 4  slot[0] = mcause
        EncCsrr(27, kCsrMepc),          // 8  x27 = mepc
        EncSd(27, 25, 8),               // 12 slot[1] = mepc
        EncCsrr(28, kCsrMtval),         // 16 x28 = mtval
        EncSd(28, 25, 16),              // 20 slot[2] = mtval
        EncSd(5, 25, 24),               // 24 slot[3] = x5 (the destination)
        EncAddi(25, 25, 32),            // 28 probe pointer += 32
        EncAddi(29, 0, 2),              // 32 x29 = illegal
        EncBne(26, 29, 36),             // 36 not illegal -> exit (lui, +36)
        EncAndi(29, 28, 3),             // 40 x29 = mtval & 3
        EncAddi(30, 0, 3),              // 44 x30 = 3 (a 32-bit encoding)
        EncBne(29, 30, 12),             // 48 compressed -> skip 2
        EncAddi(27, 27, 4),             // 52 skip 4
        EncJal(0, 8),                   // 56 -> csrw mepc
        EncAddi(27, 27, 2),             // 60 skip 2
        EncCsrrw(0, kCsrMepc, 27),      // 64 mepc <- x27
        kMretWord,                      // 68 resume
        EncLui(29, 0x80001),            // 72 exit: 0x80001 << 12, sign-extended
        EncSlli(29, 29, 32),            // 76 shift the payload up
        EncSrli(29, 29, 32),            // 80 ...and back: x29 = 0x80001000
                                        // (TOHOST). The srli trims LUI's
                                        // sign extension -- the repo's
                                        // existing hand-encoded TOHOST
                                        // sequence (tb_core_compressed.cpp);
                                        // +0x1000 does not fit ADDI's
                                        // signed 12-bit immediate.
        EncAddi(30, 0, 1),              // 84 the pass code
        EncSd(30, 29, 0),               // 88 TOHOST <- 1
        kParkWord,                      // 92 park: jal x0, 0
    };
    for (size_t i = 0; i < words.size(); i++) {
      WriteWord(kHandlerPc + 4ull * static_cast<uint64_t>(i), words[i],
                "trap handler");
    }
  }

  // ---------------------------------------------------------------- running
  void Reset(int cycles) {
    imem_.Reset();
    dmem_.Reset();
    for (int i = 0; i < cycles; i++) Cycle(true);
  }

  // Runs until the handler's TOHOST store (the frozen end-of-run signal),
  // then a short drain in which the handler's park `jal` retires. The ECALL
  // no longer stops the machine; the architectural exit protocol does.
  // Nothing after the TOHOST store is part of the contract: quiescence, the
  // ROB's end state and the free set are the machine's own business.
  void Run() {
    traps_.clear();
    trap_events_ = mosaic::EventTap();
    while (!mem_.finished()) {
      Cycle(false);
      if (cycles_ >= window_) {
        Fail("the program never reached its exit protocol (TOHOST) within " +
                 Dec(window_) + " cycles",
             Diagnose() + " traps=" + Dec(traps_.size()));
      }
    }
    for (int i = 0; i < kDrainCycles; i++) Cycle(false);
  }

  // The trap stream: one record per `o_trap_valid_o` pulse, sampled in the
  // cycle the pulse is visible.
  struct TrapObs {
    uint64_t cause, tval, epc, target;
  };

  // ---------------------------------------------------------------- checks
  void FinalChecks(const std::vector<Expect>& program) {
    // The program's retiring instructions: every entry but the terminating
    // ECALL, whose stream event is the trap checked below.
    size_t expected = 0;
    for (const Expect& want : program) {
      if (!want.is_trap) ++expected;
    }
    // Every program instruction retires, in order, and every further retire
    // belongs to the handler (at kHandlerPc), never to the program text.
    Check("every program instruction retires, in order",
          retires_.size() >= expected,
          "retired=" + Dec(retires_.size()) + " expected=" + Dec(expected) +
              " -- " + Diagnose());

    for (size_t i = 0; i < expected && i < retires_.size(); i++) {
      const mosaic::RetireEvent& event = retires_.events()[i];
      const Expect& want = program[i];
      const uint64_t want_pc = g_.reset_vector + want.pc_offset;
      const std::string label = "retire " + Dec(i);
      Check(label + " retires at its own PC", event.pc == want_pc,
            "pc=" + U64(event.pc) + " expected " + U64(want_pc));
      Check(label + " carries sequence number " + Dec(i),
            event.seq == i, "seq=" + Dec(event.seq));
      Check(label + (want.has_rd ? " writes x" + Dec(want.rd)
                                 : " writes no register"),
            event.has_rd == want.has_rd,
            "has_rd=" + Dec(event.has_rd) + " expected " + Dec(want.has_rd));
      if (want.has_rd) {
        Check(label + " writes x" + Dec(want.rd),
              event.rd == want.rd,
              "rd=x" + Dec(event.rd) + " expected x" + Dec(want.rd));
        Check(label + " carries the ISA's value",
              event.rd_value == want.value,
              "x" + Dec(event.rd) + "=" + U64(event.rd_value) + " expected " +
                  U64(want.value));
      }
      Check(label + " is neither a trap nor a store",
            !event.is_trap && !event.is_store,
            "trap=" + Dec(event.is_trap) + " store=" + Dec(event.is_store));
    }
    for (size_t i = expected; i < retires_.size(); i++) {
      Check("retire " + Dec(i) + " belongs to the handler, not the program",
            retires_.events()[i].pc >= kHandlerPc,
            "pc=" + U64(retires_.events()[i].pc) + " handler=" +
                U64(kHandlerPc));
    }

    // The two consumers are the writeback-path evidence: their values are only
    // reachable if both czero results crossed the physical register file.
    Check("both czero results reached the register-writeback path",
          retires_.events()[expected - 2].rd_value == 5 &&
              retires_.events()[expected - 1].rd_value == 5,
          "x16=" + U64(retires_.events()[expected - 2].rd_value) + " x17=" +
              U64(retires_.events()[expected - 1].rd_value));

    // The ECALL's own retirement is the stream's one trap event: it carries
    // ecall-from-M with mtval 0, writes no register -- and is not a
    // retirement, which the per-cycle counter comparison just verified.
    const Expect& ecall = program.back();
    const uint64_t ecall_pc = g_.reset_vector + ecall.pc_offset;
    Check("the ECALL is the one trap event on the stream",
          trap_events_.size() == 1,
          "trap events=" + Dec(trap_events_.size()) + " -- " + Diagnose());
    if (trap_events_.size() == 1) {
      const mosaic::RetireEvent& event = trap_events_.events()[0];
      Check("the trap event is ecall-from-M at the ECALL's own PC, writing "
            "no register",
            event.is_trap && !event.has_rd && event.pc == ecall_pc &&
                event.cause == ecall.trap_cause && event.tval == ecall.trap_tval,
            "trap=" + Dec(event.is_trap) + " has_rd=" + Dec(event.has_rd) +
                " pc=" + U64(event.pc) + " expected " + U64(ecall_pc) +
                " cause=" + U64(event.cause) + " expected " +
                U64(ecall.trap_cause) + " tval=" + U64(event.tval));
    }

    // The ECALL raised ecall-from-M: exactly one trap pulse, with the
    // privilege spec's cause, the ECALL's own PC as mepc, mtval 0, and the
    // handler (the installed Direct-mode mtvec) as the target.
    Check("the program took exactly one trap", traps_.size() == 1,
          "traps=" + Dec(traps_.size()) + " -- " + Diagnose());
    if (traps_.size() == 1) {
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
              dut_->o_csr_mepc_o == ecall_pc && dut_->o_csr_mtval_o == 0,
          "mcause=" + U64(dut_->o_csr_mcause_o) + " mepc=" +
              U64(dut_->o_csr_mepc_o) + " mtval=" + U64(dut_->o_csr_mtval_o));
    Check("the run ended through the exit protocol: TOHOST holds the pass code",
          mem_.finished() && mem_.passed() && mem_.exit_code() == 1,
          "finished=" + Dec(mem_.finished() ? 1 : 0) + " exit_code=" +
              U64(mem_.exit_code()));
    Check("the handler's probe record carries the ecall-from-M entry",
          Slot(0) == kExcEcallM && Slot(1) == ecall_pc && Slot(2) == 0,
          "mcause=" + U64(Slot(0)) + " mepc=" + U64(Slot(1)) + " mtval=" +
              U64(Slot(2)));

    // Snapshot the phase-1 result for the summary: the reserved phases below
    // reset the machine and clear the retire stream, so the summary reads these
    // stored values rather than the (then-empty) live stream.
    phase1_retires_ = retires_.size();
    phase1_cycles_ = cycles_;
    phase1_traps_ = traps_.size();
    const size_t body0 = expected - kBodyWords;
    phase1_values_[0] = retires_.events()[body0 + 3].rd_value;
    phase1_values_[1] = retires_.events()[body0 + 4].rd_value;
    phase1_values_[2] = retires_.events()[body0 + 5].rd_value;
    phase1_values_[3] = retires_.events()[body0 + 6].rd_value;
    phase1_values_[4] = retires_.events()[body0 + 13].rd_value;
    phase1_values_[5] = retires_.events()[body0 + 14].rd_value;
    phase1_values_[6] = retires_.events()[body0 + 15].rd_value;
    phase1_values_[7] = retires_.events()[body0 + 16].rd_value;
  }

  // ------------------------------------------------------ reserved neighbours
  // The other half of the decode rule: funct7 0000111 with any funct3 other than
  // 101 (eqz) or 111 (nez) is reserved and must raise a precise
  // illegal-instruction trap, not execute as a czero with a default operation.
  // One encoding is driven per phase.
  void RunReservedChecks() {
    const uint32_t kReservedFunct3[] = {0, 1, 2, 3, 4, 6};
    for (uint32_t funct3 : kReservedFunct3) {
      RunReservedPhase(funct3);
      ++reserved_phases_;
    }
  }

  std::string Summary() const {
    std::string text = "checks=" + Dec(reporter_->checks()) +
                       " cycles=" + Dec(phase1_cycles_) + " retires=" + Dec(phase1_retires_);
    text += " x5=" + U64(phase1_values_[0]) +
            " x8=" + U64(phase1_values_[1]) +
            " x11=" + U64(phase1_values_[2]) +
            " x12=" + U64(phase1_values_[3]) +
            " x21=" + U64(phase1_values_[4]) +
            " x22=" + U64(phase1_values_[5]) +
            " x16=" + U64(phase1_values_[6]) +
            " x17=" + U64(phase1_values_[7]);
    text += " reserved_phases=" + Dec(reserved_phases_) +
            " traps=" + Dec(phase1_traps_);
    return text;
  }

 private:
  // ------------------------------------------------------------- one cycle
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
      dut_->imem_rsp_len_i = 4;  // a 32-bit instruction, in bytes
    } else {
      dut_->imem_rsp_valid_i = 0;
      dut_->imem_rsp_rdata_i = 0;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = 0;
      dut_->imem_rsp_epoch_i = 0;
      dut_->imem_rsp_len_i = 0;
    }
    // The data port: the handler's probe and TOHOST stores travel it, serviced
    // by the shared DataMem model. The standalone redirect arbiter is idle.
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
    // The commit counter counts retirements only; `retires_` collects the same
    // retire-kind events (trap entries land in `trap_events_` below), so the
    // two must stay equal cycle by cycle.
    Check("the retire counter equals the event stream published so far",
          dut_->o_commit_o == static_cast<uint32_t>(retires_.size()),
          "counter=" + Dec(dut_->o_commit_o) + " events=" + Dec(retires_.size()));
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
    if (g_.retire_width >= 2) {
      Check("retirement valid lanes form a dense prefix",
            (mask & (mask + 1u)) == 0,
            "ev_valid=" + Dec(mask));
    }
    for (uint32_t lane = 0; lane < g_.retire_width && lane < 32; lane++) {
      if ((mask & (1u << lane)) == 0) continue;
      mosaic::RetireEvent event;
      event.hart = 0;
      event.seq = mosaic::PackedField(dut_->ev_seq_o, lane, g_.seq_w);
      event.pc = PayloadLane(dut_->ev_pc_o, lane);
      event.next_pc = 0;
      event.insn = 0;
      event.has_rd = mosaic::PackedField(dut_->ev_reg_we_o, lane, 1) != 0;
      event.rd = static_cast<uint8_t>(mosaic::PackedField(dut_->ev_rd_o, lane, 5));
      event.rd_value = PayloadLane(dut_->ev_value_o, lane);
      event.is_trap = mosaic::PackedField(dut_->ev_trap_o, lane, 1) != 0;
      event.cause = PayloadLane(dut_->ev_trap_cause_o, lane);
      event.tval = PayloadLane(dut_->ev_trap_tval_o, lane);
      event.is_store = mosaic::PackedField(dut_->ev_store_o, lane, 1) != 0;
      if (event.is_trap) {
        // A trap entry has no retirement behind it: it carries the trap's
        // cause/mtval/no-write identity, and the commit counter -- which
        // counts retirements only -- does not move for it. Collected
        // separately, so the counter comparison above stays exact.
        trap_events_.Record(event);
        continue;
      }
      retires_.Record(event);
    }

    const bool progressed = dut_->o_commit_o != last_commit_ ||
                            dut_->o_wb_pub_valid_o != 0 ||
                            dut_->o_dbg_alloc_ctr_o != last_alloc_;
    last_commit_ = dut_->o_commit_o;
    last_alloc_ = dut_->o_dbg_alloc_ctr_o;
    if (progressed) last_progress_ = cycles_;
  }

  // ------------------------------------------------- reserved phase
  // One reserved-funct3 run. The memory and exit state are fresh, so the
  // phase's TOHOST write is its own; the retire stream and the cycle counters
  // are reset so the phase's own event stream starts empty; the machine is
  // reset so the illegal counter starts at zero and the rejection is the only
  // thing counted.
  void RunReservedPhase(uint32_t funct3) {
    mem_ = mosaic::MemoryModel();
    retires_ = mosaic::EventTap();
    trap_events_ = mosaic::EventTap();
    traps_.clear();
    cycles_ = 0;
    last_commit_ = 0;
    last_alloc_ = 0;
    last_progress_ = 0;
    // Fresh image: the startup (mtvec <- the handler from x28, its actual
    // source; the probe pointer, formed positive because RV64 LUI
    // sign-extends; and the x5 sentinel the reserved encoding names, written
    // by software), the reserved encoding, then ECALL filler. A mutant that
    // executes the reserved encoding as a czero writes x5 and shows up as a
    // missing cause-2 trap plus a clobbered sentinel, not as a silent pass.
    uint64_t addr = g_.reset_vector;
    auto put = [&](uint32_t word) {
      WriteWord(addr, word, "reserved phase image");
      addr += 4;
    };
    put(EncAddi(28, 0, 1));
    put(EncSlli(28, 28, 31));          // x28 = 0x8000_0000
    put(EncAddi(28, 28, 0x400));       // x28 = the handler
    put(EncCsrrw(0, kCsrMtvec, 28));   // mtvec <- x28
    put(EncAddi(25, 28, 0x200));       // x25 = the handler's probe pointer
    put(EncAddi(5, 0, 0x5A));          // the destination sentinel
    const uint64_t reserved_pc = addr;
    put(CzeroWord(funct3, 5, 7, 6)); // the reserved encoding
    for (int i = 0; i < kFillerWords; i++) put(kEcallWord);
    LoadHandler();
    Reset(kResetCycles);
    while (!mem_.finished()) {
      Cycle(false);
      if (cycles_ >= window_) {
        Fail("the reserved encoding never reached its exit protocol within " +
                 Dec(window_) + " cycles",
             "czero.* with reserved funct3 " + Dec(funct3) + ": " + Diagnose() +
                 " traps=" + Dec(traps_.size()));
      }
    }
    for (int i = 0; i < kDrainCycles; i++) Cycle(false);

    const std::string op = "czero.* with reserved funct3 " + Dec(funct3);
    // Two traps: the reserved encoding as illegal-instruction, then the
    // ECALL filler the handler's recovery resumed into.
    Check(op + " takes exactly two traps (the refusal, then the post-recovery "
          "ECALL)",
          traps_.size() == 2, "traps=" + Dec(traps_.size()) + " -- " + Diagnose());
    if (traps_.size() == 2) {
      Check(op + " is refused as illegal-instruction (cause 2) at its own PC, "
            "with its instruction bits in mtval, vectored to the handler",
            traps_[0].cause == kExcIllegal && traps_[0].epc == reserved_pc &&
                traps_[0].tval == CzeroWord(funct3, 5, 7, 6) &&
                traps_[0].target == kHandlerPc,
            "cause=" + U64(traps_[0].cause) + " epc=" + U64(traps_[0].epc) +
                " expected " + U64(reserved_pc) + " tval=" +
                U64(traps_[0].tval) + " target=" + U64(traps_[0].target));
      Check(op + " recovers precisely: the resume lands on the next "
            "instruction and its ECALL raises ecall-from-M",
            traps_[1].cause == kExcEcallM &&
                traps_[1].epc == reserved_pc + 4 && traps_[1].tval == 0,
            "cause=" + U64(traps_[1].cause) + " epc=" + U64(traps_[1].epc) +
                " expected " + U64(reserved_pc + 4) + " tval=" +
                U64(traps_[1].tval));
    }

    // The same two refusals on the event stream, each a trap entry that
    // writes no register; the committed stream carries no instruction from
    // the reserved encoding on -- a mutant that executes the encoding retires
    // it and is named here as well as by the missing trap.
    const uint64_t want_pc[2] = {reserved_pc, reserved_pc + 4};
    const uint64_t want_cause[2] = {kExcIllegal, kExcEcallM};
    const uint64_t want_tval[2] = {CzeroWord(funct3, 5, 7, 6), 0};
    Check(op + " publishes exactly its two trap events",
          trap_events_.size() == 2,
          "trap events=" + Dec(trap_events_.size()) + " -- " + Diagnose());
    for (size_t e = 0; e < 2 && e < trap_events_.size(); e++) {
      const mosaic::RetireEvent& event = trap_events_.events()[e];
      Check(op + ": trap event " + Dec(e) + " is the refusal the ISA "
            "specifies, writing no register",
            event.is_trap && !event.has_rd && event.pc == want_pc[e] &&
                event.cause == want_cause[e] && event.tval == want_tval[e],
            "pc=" + U64(event.pc) + " expected " + U64(want_pc[e]) +
                " cause=" + U64(event.cause) + " expected " +
                U64(want_cause[e]) + " tval=" + U64(event.tval) +
                " expected " + U64(want_tval[e]) + " has_rd=" +
                Dec(event.has_rd));
    }
    for (const mosaic::RetireEvent& event : retires_.events()) {
      Check(op + " commits no instruction from the reserved encoding on",
            event.pc < reserved_pc || event.pc >= kHandlerPc,
            "pc=" + U64(event.pc) + " reserved=" + U64(reserved_pc));
    }

    // The handler's own record of both entries, read back from RAM. Both
    // entries carry the x5 sentinel: the refusal left the destination
    // untouched.
    const uint64_t want[2][4] = {
        {kExcIllegal, reserved_pc, CzeroWord(funct3, 5, 7, 6), 0x5A},
        {kExcEcallM, reserved_pc + 4, 0, 0x5A},
    };
    for (int e = 0; e < 2; e++) {
      bool ok = true;
      std::string got;
      for (int f = 0; f < 4; f++) {
        const uint64_t v = Slot(4 * e + f);
        ok = ok && v == want[e][f];
        got += " " + U64(v);
      }
      Check(op + ": handler probe entry " + Dec(e) +
                " records mcause/mepc/mtval and the untouched x5",
            ok, "got{" + got + " } expected {" + U64(want[e][0]) + " " +
                    U64(want[e][1]) + " " + U64(want[e][2]) + " " +
                    U64(want[e][3]) + "}");
    }
    Check(op + " ends through the exit protocol: TOHOST holds the pass code",
          mem_.finished() && mem_.passed() && mem_.exit_code() == 1,
          "finished=" + Dec(mem_.finished() ? 1 : 0) + " exit_code=" +
              U64(mem_.exit_code()));
    Check(op + ": the m-mode CSRs carry the final (ecall) trap",
          dut_->o_csr_mcause_o == kExcEcallM &&
              dut_->o_csr_mepc_o == reserved_pc + 4 &&
              dut_->o_csr_mtval_o == 0,
          "mcause=" + U64(dut_->o_csr_mcause_o) + " mepc=" +
              U64(dut_->o_csr_mepc_o) + " mtval=" + U64(dut_->o_csr_mtval_o));
  }

  // ------------------------------------------------------------ diagnosis
  std::string Diagnose() const {
    std::string text = "ROB head pc=" + U64(dut_->o_dbg_head_pc_o) +
                       " head_rd=x" + Dec(dut_->o_dbg_desc_rd_o[0]) +
                       " retired=" + Dec(dut_->o_commit_o) +
                       " allocated=" + Dec(dut_->o_dbg_alloc_ctr_o) +
                       " inserted=" + Dec(dut_->o_dbg_ins_ctr_o) +
                       " occupied=" + Dec(dut_->o_rob_occupied_o) +
                       " illegal=" + Dec(dut_->o_illegal_o) +
                       " wb_wr=" + Dec(dut_->o_wb_wr_o) +
                       " wb_wake=" + Dec(dut_->o_wb_wake_o) +
                       " last_progress=cycle " + Dec(last_progress_);
    return text;
  }

  // -------------------------------------------------------- rename probes
  // The handler's probe slot: dword `n` of entry 0 (the slot pointer advances
  // by 32 per entry, so dword 4*n + f is entry n, field f).
  uint64_t Slot(uint64_t n) {
    uint64_t v = 0;
    mem_.Read(kSlotBase + 8ull * n, 8, &v);
    return v;
  }
  uint64_t MapEntry(uint32_t arch) const {
    const unsigned map_w = g_.prf_tag_w + g_.int_gen_w;
    return WideBits(dut_->o_dbg_spec_map_o, arch * map_w, map_w);
  }
  uint64_t MapTag(uint32_t arch) const {
    return MapEntry(arch) & ((1ull << g_.prf_tag_w) - 1ull);
  }

  // ---------------------------------------------------------------- helpers
  void Check(const std::string& what, bool ok, const std::string& detail) {
    reporter_->Check(ok, what + (ok ? "" : " -- " + detail));
    if (!ok) Fail(what, detail);
  }

  void WriteWord(uint64_t addr, uint32_t word, const char* what) {
    const mosaic::AccessStatus status = mem_.Write(addr, 4, word);
    if (status != mosaic::AccessStatus::kOk) {
      Fail("the " + std::string(what) + " image could not be written",
           "address " + U64(addr) + ": " + mosaic::AccessStatusName(status));
    }
  }

  Vmosaic_core_tb* dut_;
  mosaic::ClockDriver* clk_;
  mosaic::Reporter* reporter_;
  Geometry g_;
  // Owned so a phase can start from fresh memory and a fresh exit state:
  // finished()/exit_code() are one-shot, and each program must exit through
  // its own TOHOST write.
  mosaic::MemoryModel mem_;
  Imem imem_;
  mosaic_ref::DataMem dmem_;
  mosaic::BusResetGate bus_reset_;
  uint64_t window_;

  uint32_t ret_mask_ = 0;
  uint64_t cycles_ = 0;
  mosaic::EventTap retires_;
  mosaic::EventTap trap_events_;
  std::vector<TrapObs> traps_;
  uint64_t last_commit_ = 0;
  uint64_t last_alloc_ = 0;
  uint64_t last_progress_ = 0;
  // Phase-1 summary snapshot (see FinalChecks) and the reserved-phase count.
  uint64_t phase1_values_[8] = {};
  size_t phase1_retires_ = 0;
  uint64_t phase1_cycles_ = 0;
  uint64_t phase1_traps_ = 0;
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

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  mosaic::ClockDriver clk;
  Vmosaic_core_tb dut;

  std::string detail;
  bool passed = true;
  try {
    dut.clk = 0;
    dut.rst = 0;
    dut.eval();
    const Geometry geometry = ReadGeometry(&dut);

    Driver driver(&dut, &clk, &reporter, geometry, kStallWindow);
    const std::vector<Expect> program = BuildProgram();
    driver.GeometryChecks(program);
    driver.LoadProgram(program);
    driver.LoadHandler();
    driver.Reset(kResetCycles);
    driver.Run();
    driver.FinalChecks(program);
    // The illegal half of the decode rule, after the legal program: each
    // reserved funct3 under Zicond's funct7 must raise the precise
    // illegal-instruction trap, not execute.
    driver.RunReservedChecks();
    detail = driver.Summary();
  } catch (const Failure& f) {
    reporter.Mismatch(f.what, "the Zicond instructions execute through the core",
                      "the machine stalled or produced the wrong value");
    passed = false;
    detail = "contract violated: " + f.what;
  }

  dut.final();
  reporter.Check(passed, "no contract violation");
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
