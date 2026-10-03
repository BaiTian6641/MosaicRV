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
// It ends in an ECALL, which dispatch refuses and which stops the machine
// cleanly at a rename boundary with an empty ROB (the same stopping rule
// CASE=core.unwritten_reg_read uses). The seventeen instructions before it must
// retire in order, instruction by instruction.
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
//   2. the machine's retire counter equals the published event stream;
//   3. the two consumers retire with the value that is only reachable if both
//      czero results travelled through the register-writeback path;
//   4. the machine stops at the refused ECALL, quiesces with an empty ROB, and
//      leaves no squash, journal overflow, illegal decode or memory fault;
//   5. x0's tag is never marked written, and exactly fifteen PRF writes occurred
//      (the fifteen non-x0 destinations), so the x0 discards really were
//      discards;
//   6. the writeback path carried the completions and at least one wakeup that
//      the two consumers needed;
//   7. the reserved neighbours trap: a second phase, one run per reserved
//      funct3 (000, 001, 010, 011, 100, 110) under Zicond's funct7 0000111,
//      requires each to stop the machine as an illegal decode with exactly one
//      illegal count and nothing retired -- so the decode predicate is
//      "funct7 matches AND funct3 is 101 or 111", not "funct7 matches".
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <deque>
#include <string>
#include <vector>

#include "Vmosaic_core_tb.h"
#include "event_tap.h"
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
const uint32_t kProgram[] = {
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
    0x00000073u,  // ecall
};
constexpr int kProgWords = static_cast<int>(sizeof(kProgram) / sizeof(kProgram[0]));
constexpr uint32_t kEcallWord = 0x00000073u;
// ECALL for every word past the program, so a fetch that runs off the end of the
// program stops the machine as a refused macro rather than as an illegal decode.
// The window is generous because the front end keeps fetching while the refused
// ECALL works its way to dispatch; eight words was enough for a four-word
// program, but the lookahead grows with the number of instructions still in
// flight, so this covers the deepest window of this program.
constexpr int kFillerWords = 64;

// The Zicond encoding with the funct3 taken as a parameter, so the reserved
// neighbours can be driven through the same encoder as the two legal forms.
constexpr uint32_t CzeroWord(uint32_t funct3, uint32_t rd, uint32_t rs1, uint32_t rs2) {
  return (0x07u << 25) | (rs2 << 20) | (rs1 << 15) | (funct3 << 12) | (rd << 7) | 0x33u;
}

// The architectural result the ISA gives, instruction by instruction. Written
// from the ISA text, not from the DUT. `has_rd` is false exactly for the two
// instructions whose destination is x0.
struct Expect {
  uint64_t pc_offset;
  uint32_t rd;
  bool has_rd;
  uint64_t value;
};
const Expect kExpected[17] = {
    {0x00, 6, true, 0},   // addi x6, x0, 0
    {0x04, 7, true, 5},   // addi x7, x0, 5
    {0x08, 10, true, 1},  // addi x10, x0, 1
    {0x0C, 5, true, 0},   // czero.eqz x5, x7, x6   (rs2 == 0)
    {0x10, 8, true, 5},   // czero.nez x8, x7, x6   (rs2 == 0 -> rs1)
    {0x14, 11, true, 5},  // czero.eqz x11, x7, x10 (rs2 != 0 -> rs1)
    {0x18, 12, true, 0},  // czero.nez x12, x7, x10 (rs2 != 0 -> 0)
    {0x1C, 0, false, 0},  // czero.eqz x0, x7, x10  (discarded)
    {0x20, 0, false, 0},  // czero.nez x0, x7, x6   (discarded)
    {0x24, 13, true, 5},  // czero.eqz x13, x11, x11 (rs1 == rs2 != 0)
    {0x28, 15, true, 0},  // czero.nez x15, x11, x11 (rs1 == rs2 != 0)
    {0x2C, 20, true, 1},  // addi x20, x0, 1
    {0x30, 20, true, 0x100000000ull},  // slli x20, x20, 32
    {0x34, 21, true, 5},  // czero.eqz x21, x7, x20 (rs2 = 1<<32 is nonzero)
    {0x38, 22, true, 0},  // czero.nez x22, x7, x20 (rs2 = 1<<32 is nonzero)
    {0x3C, 16, true, 5},  // add x16, x5, x8
    {0x40, 17, true, 5},  // add x17, x12, x11
};
constexpr int kExpectedRetires = 17;
// The non-x0 destinations: two of the seventeen instructions write nothing.
constexpr uint32_t kExpectedRegWrites = 15;

// The bounded observation window. A correct run retires the whole program in a
// few tens of cycles; the window is only reached if the machine stops making
// progress, and the case must say so rather than sit until --max-cycles.
constexpr uint64_t kStallWindow = 2000;
constexpr int kResetCycles = 4;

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

uint64_t PackedLane(uint64_t packed, uint32_t lane, uint32_t width) {
  if (width >= 64) return packed;
  return (packed >> (lane * width)) & ((1ull << width) - 1ull);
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
  };

  Imem(mosaic::MemoryModel* mem, int latency) : mem_(mem), latency_(latency) {}

  void Reset() {
    inflight_.clear();
    ready_.clear();
  }

  bool HasResponse() const { return !ready_.empty(); }
  const Request& Response() const { return ready_.front(); }
  uint64_t ResponseWord() { return Word(ready_.front().addr); }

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
        ready_.push_back(inflight_[i].req);
        inflight_.erase(inflight_.begin() + static_cast<long>(i));
      } else {
        ++i;
      }
    }
  }

  uint64_t Word(uint64_t addr) {
    uint64_t value = 0;
    if (mem_->Read(addr, 4, &value) != mosaic::AccessStatus::kOk) {
      ++faults_;
      return kEcallWord;  // a runaway fetch stops the machine cleanly
    }
    return value & 0xffffffffull;
  }

  uint64_t faults() const { return faults_; }

 private:
  struct Entry {
    Request req;
    int left = 0;
  };

  mosaic::MemoryModel* mem_;
  int latency_;
  std::deque<Entry> inflight_;
  std::deque<Request> ready_;
  uint64_t faults_ = 0;
};

// ============================================================================
// The driver
// ============================================================================
class Driver {
 public:
  Driver(Vmosaic_core_tb* dut, mosaic::ClockDriver* clk, mosaic::Reporter* reporter,
         const Geometry& g, mosaic::MemoryModel* mem, uint64_t window)
      : dut_(dut), clk_(clk), reporter_(reporter), g_(g), mem_(mem), imem_(mem, 1),
        window_(window) {
    ret_mask_ = (g.retire_width >= 32) ? 0xffffffffu : ((1u << g.retire_width) - 1u);
  }

  // ------------------------------------------------------------- geometry
  void GeometryChecks() {
    Check("this case runs the 64-bit two-cluster core",
          g_.xlen == 64 && g_.clusters == 2,
          "XLEN=" + Dec(g_.xlen) + " clusters=" + Dec(g_.clusters));
    Check("the program is encoded at the profile's reset vector",
          g_.reset_vector == 0x80000000ull,
          "reset vector=" + U64(g_.reset_vector));
    Check("the program fits the ROB window",
          kProgWords <= static_cast<int>(g_.rob_entries),
          "program words=" + Dec(kProgWords) + " ROB entries=" + Dec(g_.rob_entries));
    Check("the observation window fits the case's cycle budget",
          window_ <= 2000 && g_.retire_width >= 1,
          "window=" + Dec(window_));
  }

  // ---------------------------------------------------------- program image
  void LoadProgram() {
    for (int i = 0; i < kProgWords; i++) {
      WriteWord(g_.reset_vector + 4ull * static_cast<uint64_t>(i), kProgram[i], "program");
    }
    for (int i = 0; i < kFillerWords; i++) {
      const uint64_t addr = g_.reset_vector + 4ull * static_cast<uint64_t>(kProgWords + i);
      WriteWord(addr, kEcallWord, "ECALL filler");
    }
  }

  // ---------------------------------------------------------------- running
  void Reset(int cycles) {
    imem_.Reset();
    for (int i = 0; i < cycles; i++) Cycle(true);
  }

  void Run() {
    while (true) {
      Cycle(false);
      if (dut_->o_commit_o >= kExpectedRetires && dut_->o_rob_occupied_o == 0 &&
          dut_->o_stopped_o != 0) {
        return;
      }
      if (cycles_ >= window_) {
        if (dut_->o_commit_o < kExpectedRetires) {
          Fail("no retire within " + Dec(window_) + " cycles", Diagnose());
        }
        Fail("the machine retired but did not quiesce within " + Dec(window_) + " cycles",
             Diagnose());
      }
    }
  }

  // ---------------------------------------------------------------- checks
  void FinalChecks() {
    Check("seventeen instructions retire, and nothing else",
          retires_.size() == static_cast<size_t>(kExpectedRetires),
          "retired=" + Dec(retires_.size()) + " -- " + Diagnose());

    for (int i = 0; i < kExpectedRetires; i++) {
      const mosaic::RetireEvent& event = retires_.events()[static_cast<size_t>(i)];
      const uint64_t want_pc = g_.reset_vector + kExpected[i].pc_offset;
      Check("retire " + Dec(i) + " is the program's instruction " + Dec(i),
            event.pc == want_pc,
            "pc=" + U64(event.pc) + " expected " + U64(want_pc));
      Check("retire " + Dec(i) + " carries sequence number " + Dec(i),
            event.seq == static_cast<uint64_t>(i), "seq=" + Dec(event.seq));
      Check("retire " + Dec(i) + " writes x" + Dec(kExpected[i].rd) +
                (kExpected[i].has_rd ? "" : " (x0: no register write)"),
            event.has_rd == kExpected[i].has_rd,
            "has_rd=" + Dec(event.has_rd) + " expected " + Dec(kExpected[i].has_rd));
      if (kExpected[i].has_rd) {
        Check("retire " + Dec(i) + " writes x" + Dec(kExpected[i].rd),
              event.rd == kExpected[i].rd,
              "rd=x" + Dec(event.rd) + " expected x" + Dec(kExpected[i].rd));
        Check("retire " + Dec(i) + " carries the ISA's value",
              event.rd_value == kExpected[i].value,
              "x" + Dec(kExpected[i].rd) + "=" + U64(event.rd_value) + " expected " +
                  U64(kExpected[i].value));
      }
      Check("retire " + Dec(i) + " is neither a trap nor a store",
            !event.is_trap && !event.is_store,
            "trap=" + Dec(event.is_trap) + " store=" + Dec(event.is_store));
    }

    // The two consumers are the writeback-path evidence: their values are only
    // reachable if both czero results crossed the physical register file.
    Check("both czero results reached the register-writeback path",
          retires_.events()[15].rd_value == 5 && retires_.events()[16].rd_value == 5,
          "x16=" + U64(retires_.events()[15].rd_value) + " x17=" +
              U64(retires_.events()[16].rd_value));

    Check("exactly the fifteen non-x0 destinations were written; x0 was written by "
          "neither czero",
          dut_->o_wb_wr_o == kExpectedRegWrites,
          "wb_wr=" + Dec(dut_->o_wb_wr_o) + " expected " + Dec(kExpectedRegWrites));

    Check("the ECALL is refused, not executed",
          dut_->o_unsupported_o >= 1 && dut_->o_illegal_o == 0,
          "unsupported=" + Dec(dut_->o_unsupported_o) + " illegal=" + Dec(dut_->o_illegal_o));
    Check("the ten legal czero instructions (funct3 101 and 111) retired without "
          "any illegal decode",
          dut_->o_illegal_o == 0,
          "illegal=" + Dec(dut_->o_illegal_o));
    Check("the machine stops at the refused ECALL", dut_->o_stopped_o != 0,
          "stopped=" + Dec(dut_->o_stopped_o));
    Check("the ROB is empty and the machine is quiescent",
          dut_->o_rob_occupied_o == 0,
          "occupied=" + Dec(dut_->o_rob_occupied_o));
    Check("the empty ROB is at a rename boundary",
          dut_->o_rename_boundary_o != 0 && dut_->o_desc_live_o == 0,
          "boundary=" + Dec(dut_->o_rename_boundary_o) + " desc_live=" +
              Dec(dut_->o_desc_live_o));
    Check("no squash, no journal overflow and no squashed allocation",
          dut_->o_squash_nc_o == 0 && dut_->o_squash_under_o == 0 &&
              dut_->o_journal_ovf_o == 0,
          "squash_nc=" + Dec(dut_->o_squash_nc_o) + " under=" + Dec(dut_->o_squash_under_o) +
              " journal=" + Dec(dut_->o_journal_ovf_o));
    Check("every fetch and every retire was inside the memory map",
          imem_.faults() == 0 && mem_->access_fault_count() == 0,
          "imem faults=" + Dec(imem_.faults()) + " model faults=" +
              Dec(mem_->access_fault_count()));

    // The hardwired-zero rule, read off the DUT's rename state: x0's tag is
    // never allocated (gen_valid) and never marked written (wb_done), so the two
    // x0 destinations in the program really were discarded.
    Check("x0's tag is never marked written by the two czero x0 destinations",
          GenValid(0) == 0 && WbDone(0) == 0,
          "gen_valid=" + Dec(GenValid(0)) + " wb_done=" + Dec(WbDone(0)));

    Check("the free set is back to its reset population",
          dut_->o_free_count_o == (g_.prf_entries - 32),
          "free=" + Dec(dut_->o_free_count_o) + " expected " +
              Dec(g_.prf_entries - 32));
    Check("the writeback path carried the completions and the wakeups the two "
          "consumers needed",
          dut_->o_wb_wr_o >= kExpectedRegWrites && dut_->o_wb_wake_o >= 2,
          "wb_wr=" + Dec(dut_->o_wb_wr_o) + " wb_wake=" + Dec(dut_->o_wb_wake_o));

    // Snapshot the phase-1 result for the summary: the reserved phases below
    // reset the machine and clear the retire stream, so the summary reads these
    // stored values rather than the (then-empty) live stream.
    phase1_retires_ = retires_.size();
    phase1_cycles_ = cycles_;
    phase1_values_[0] = retires_.events()[3].rd_value;
    phase1_values_[1] = retires_.events()[4].rd_value;
    phase1_values_[2] = retires_.events()[5].rd_value;
    phase1_values_[3] = retires_.events()[6].rd_value;
    phase1_values_[4] = retires_.events()[13].rd_value;
    phase1_values_[5] = retires_.events()[14].rd_value;
    phase1_values_[6] = retires_.events()[15].rd_value;
    phase1_values_[7] = retires_.events()[16].rd_value;
  }

  // ------------------------------------------------------ reserved neighbours
  // The other half of the decode rule: funct7 0000111 with any funct3 other than
  // 101 (eqz) or 111 (nez) is reserved and must be refused as an illegal
  // instruction, not executed as a czero with a default operation. Each phase
  // resets the machine, places one reserved encoding at the reset vector, and
  // requires the illegal refusal. The machine stops at the first macro it cannot
  // decode, so one encoding is driven per phase.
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
            " stopped=" + Dec(dut_->o_stopped_o) + " free=" + Dec(dut_->o_free_count_o);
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
      dut_->imem_rsp_fault_i = 0;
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
    // The data port and the standalone redirect arbiter are idle: this case
    // uses neither.
    dut_->dmem_req_ready_i = 1;
    dut_->dmem_rsp_valid_i = 0;
    dut_->dmem_rsp_rdata_i = 0;
    dut_->dmem_rsp_fault_i = 0;
    dut_->arb_req_valid0_i = 0;
    dut_->arb_req_valid1_i = 0;
    dut_->arb_req_pc0_i = 0;
    dut_->arb_req_pc1_i = 0;
    dut_->arb_req_idx0_i = 0;
    dut_->arb_req_idx1_i = 0;
    dut_->arb_req_gen0_i = 0;
    dut_->arb_req_gen1_i = 0;
    dut_->arb_req_taken0_i = 0;
    dut_->arb_req_taken1_i = 0;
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
  }

  void Observe() {
    Check("the retire counter equals the event stream published so far",
          dut_->o_commit_o == static_cast<uint32_t>(retires_.size()),
          "counter=" + Dec(dut_->o_commit_o) + " events=" + Dec(retires_.size()));
    Check("ROB occupancy is within the ROB",
          dut_->o_rob_occupied_o <= g_.rob_entries,
          "occupied=" + Dec(dut_->o_rob_occupied_o));

    const uint32_t mask = static_cast<uint32_t>(dut_->ev_valid_o) & ret_mask_;
    if (g_.retire_width >= 2) {
      Check("retire lane 1 is never set without lane 0",
            ((mask & 2u) == 0) || ((mask & 1u) != 0),
            "ev_valid=" + Dec(mask));
    }
    for (uint32_t lane = 0; lane < g_.retire_width && lane < 32; lane++) {
      if ((mask & (1u << lane)) == 0) continue;
      mosaic::RetireEvent event;
      event.hart = 0;
      event.seq = PackedLane(static_cast<uint64_t>(dut_->ev_seq_o), lane, g_.seq_w);
      event.pc = PayloadLane(dut_->ev_pc_o, lane);
      event.next_pc = 0;
      event.insn = 0;
      event.has_rd = PackedLane(static_cast<uint64_t>(dut_->ev_reg_we_o), lane, 1) != 0;
      event.rd = static_cast<uint8_t>(PackedLane(static_cast<uint64_t>(dut_->ev_rd_o),
                                                 lane, 5));
      event.rd_value = PayloadLane(dut_->ev_value_o, lane);
      event.is_trap = PackedLane(static_cast<uint64_t>(dut_->ev_trap_o), lane, 1) != 0;
      event.is_store = PackedLane(static_cast<uint64_t>(dut_->ev_store_o), lane, 1) != 0;
      retires_.Record(event);
      retire_cycles_.push_back(cycles_);
    }

    const bool progressed = dut_->o_commit_o != last_commit_ ||
                            dut_->o_wb_pub_valid_o != 0 ||
                            dut_->o_dbg_alloc_ctr_o != last_alloc_;
    last_commit_ = dut_->o_commit_o;
    last_alloc_ = dut_->o_dbg_alloc_ctr_o;
    if (progressed) last_progress_ = cycles_;
  }

  // ------------------------------------------------- reserved phase
  // One reserved-funct3 run. The retire stream and the cycle counters are reset
  // so the phase's own event stream starts empty; the machine is reset so the
  // illegal counter starts at zero and the rejection is the only thing counted.
  void RunReservedPhase(uint32_t funct3) {
    retires_ = mosaic::EventTap();
    retire_cycles_.clear();
    cycles_ = 0;
    last_commit_ = 0;
    last_alloc_ = 0;
    last_progress_ = 0;
    WriteWord(g_.reset_vector, CzeroWord(funct3, 5, 7, 6), "reserved czero");
    Reset(kResetCycles);
    while (dut_->o_stopped_o == 0 && cycles_ < window_) Cycle(false);

    const std::string op = "czero.* with reserved funct3 " + Dec(funct3);
    Check(op + " stops the machine as an illegal instruction",
          dut_->o_stopped_o != 0,
          "stopped=" + Dec(dut_->o_stopped_o) + " -- " + Diagnose());
    Check(op + " is refused as an illegal decode, not executed as a czero",
          dut_->o_illegal_o == 1,
          "illegal=" + Dec(dut_->o_illegal_o) + " (expected exactly 1)");
    Check(op + " retires nothing", dut_->o_commit_o == 0,
          "retired=" + Dec(dut_->o_commit_o));
    Check(op + " leaves the ROB empty", dut_->o_rob_occupied_o == 0,
          "occupied=" + Dec(dut_->o_rob_occupied_o));
  }

  // ------------------------------------------------------------ diagnosis
  std::string Diagnose() const {
    std::string text = "ROB head pc=" + U64(dut_->o_dbg_head_pc_o) +
                       " head_rd=x" + Dec(dut_->o_dbg_desc_rd0_o) +
                       " retired=" + Dec(dut_->o_commit_o) +
                       " allocated=" + Dec(dut_->o_dbg_alloc_ctr_o) +
                       " inserted=" + Dec(dut_->o_dbg_ins_ctr_o) +
                       " occupied=" + Dec(dut_->o_rob_occupied_o) +
                       " stopped=" + Dec(dut_->o_stopped_o) +
                       " wb_wr=" + Dec(dut_->o_wb_wr_o) +
                       " wb_wake=" + Dec(dut_->o_wb_wake_o) +
                       " last_progress=cycle " + Dec(last_progress_);
    return text;
  }

  // -------------------------------------------------------- rename probes
  uint64_t MapEntry(uint32_t arch) const {
    const unsigned map_w = g_.prf_tag_w + g_.int_gen_w;
    return WideBits(dut_->o_dbg_spec_map_o, arch * map_w, map_w);
  }
  uint64_t MapTag(uint32_t arch) const {
    return MapEntry(arch) & ((1ull << g_.prf_tag_w) - 1ull);
  }
  uint64_t GenValid(uint64_t tag) const {
    return WideBits(dut_->o_dbg_gen_valid_o, static_cast<unsigned>(tag), 1);
  }
  uint64_t WbDone(uint64_t tag) const {
    return WideBits(dut_->o_dbg_wb_done_o, static_cast<unsigned>(tag), 1);
  }

  // ---------------------------------------------------------------- helpers
  void Check(const std::string& what, bool ok, const std::string& detail) {
    reporter_->Check(ok, what + (ok ? "" : " -- " + detail));
    if (!ok) Fail(what, detail);
  }

  void WriteWord(uint64_t addr, uint32_t word, const char* what) {
    const mosaic::AccessStatus status = mem_->Write(addr, 4, word);
    if (status != mosaic::AccessStatus::kOk) {
      Fail("the " + std::string(what) + " image could not be written",
           "address " + U64(addr) + ": " + mosaic::AccessStatusName(status));
    }
  }

  Vmosaic_core_tb* dut_;
  mosaic::ClockDriver* clk_;
  mosaic::Reporter* reporter_;
  Geometry g_;
  mosaic::MemoryModel* mem_;
  Imem imem_;
  mosaic::BusResetGate bus_reset_;
  uint64_t window_;

  uint32_t ret_mask_ = 0;
  uint64_t cycles_ = 0;
  mosaic::EventTap retires_;
  std::vector<uint64_t> retire_cycles_;
  uint64_t last_commit_ = 0;
  uint64_t last_alloc_ = 0;
  uint64_t last_progress_ = 0;
  // Phase-1 summary snapshot (see FinalChecks) and the reserved-phase count.
  uint64_t phase1_values_[8] = {};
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
    driver.LoadProgram();
    driver.Reset(kResetCycles);
    driver.Run();
    driver.FinalChecks();
    // The illegal half of the decode rule, after the legal program: each
    // reserved funct3 under Zicond's funct7 must be refused, not executed.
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
