// ============================================================================
// tb_core_cbo.cpp -- CASE=core.cbo_program, work package I-093, the
// Zicbom/Zicbop/Zicboz cache-block group.
//
// ---------------------------------------------------------------- encodings
//
// Every encoding below is built from the ratified text -- riscv-isa-manual,
// `src/unpriv/cmo.adoc`, the wavedrom blocks of the eight instructions defined
// there -- and not from a mnemonic table guessed at:
//
//   cbo.inval   0001111 00000 010 rs1 0000_0000_0000
//   cbo.clean   0001111 00000 010 rs1 0000_0000_0001
//   cbo.flush   0001111 00000 010 rs1 0000_0000_0010
//   cbo.zero    0001111 00000 010 rs1 0000_0000_0100
//   prefetch.i  0010011 00000 110 rs1 imm[11:5] 0_0000
//   prefetch.r  0010011 00000 110 rs1 imm[11:5] 0_0001
//   prefetch.w  0010011 00000 110 rs1 imm[11:5] 0_0011
//
// The CBO opcode is MISC-MEM (0001111) and funct3 is 010; the operation is the
// rs2 field, i.e. imm[4:0] with imm[11:5] = 0 and rd = 0. Every other value of
// those fields is a reserved encoding and must be an illegal instruction. The
// prefetch encodings are ORI with rd = 0 -- the base ISA already defines "ORI
// with rd = x0" as a HINT -- and imm[4:0] selects the hint.
//
// ------------------------------------------------------------- what each does
//
// The semantics are cmo.adoc's, and they are *different from each other*, which
// is what this case pins:
//
//   cbo.inval  an invalidate: the copy is deallocated. No write transfer is
//              performed, so modified data in the copy is dropped (the
//              load-value axiom permits that -- norm:invalidate_load_val_* --
//              and the spec's own note calls the resulting stale-data exposure
//              the reason software must clean before permitting a lower
//              privilege to invalidate).
//   cbo.clean  a clean: the copy is written back if modified and then KEPT.
//   cbo.flush  a flush: the clean followed by the invalidate.
//   cbo.zero   stores of zeros to the whole block; a block that is not cached
//              is zeroed in memory directly.
//   prefetch.* a HINT. "An implementation may opt to cache a copy ... but this
//              behavior is not required", it raises no illegal-instruction or
//              virtual-instruction exception, and if access is not permitted it
//              "does not raise any exceptions and shall not access any caches or
//              memory". This core implements the permitted no-op: the hints
//              retire, write nothing, fault nothing and touch no memory. The
//              case therefore *requires* no fault, no register write and no
//              data-port transaction -- including for a hint at a device
//              address and at an address in no region at all.
//
// None of the four CBO instructions may raise an address-misaligned exception
// (norm:no_addr_misaligned_excep), so an address that is not block-aligned names
// the block that CONTAINS it. A 64 B block divides a 4 KiB page, so a block can
// never straddle a page boundary; what a page boundary can do is put an address
// in the first byte of the next page, and the case carries that address in its
// own scenario: the operation must land on the block inside the address's own
// page.
//
// --------------------------------------------------------------- the address
//
// A CBO computes its effective address exactly as a load or store does, from
// `rs1` and a zero offset, through the same pointer-masking transform
// (`mosaic_pkg::pmm_data_addr`, Zpm 17.1.2.6 lists CMO among the accesses it
// covers). The pointer-masking scenario runs a CBO on a tagged address under
// MPRV/MPP=U with senvcfg.PMM = 2'b10 and requires it to act on the untagged
// block; a CBO that skipped the transform would name an address in no region and
// trap.
//
// ---------------------------------------------------------------- what faults
//
//   * a reserved encoding                -> illegal instruction, no retire;
//   * an address in no region, or in a
//     region no store may write           -> store access fault (cause 7) with
//                                            the effective address in tval;
//   * an address a permitted CBO names
//     (a device region, say)              -> NO fault: a CBO is permitted
//                                            wherever a store is.
//
// ------------------------------------------------------------- the controls
//
// tools/run_cbo_controls.py rebuilds this case from a deleted build directory
// with one defect injected at a time and requires each to fail here by name:
//
//   MOSAIC_CORE_MUTANT_CBO_RESERVED_LEGAL  a reserved encoding executes
//   MOSAIC_CACHE_MUTANT_CBO_INVAL_AS_CLEAN an invalidate behaves like a clean
//   MOSAIC_CACHE_MUTANT_CBO_ZERO_NOP       cbo.zero writes nothing
//   MOSAIC_CORE_MUTANT_CBO_IGNORE_PMM      the CBO address skips the transform
//   MOSAIC_LSU_MUTANT_CBO_TRAP_MISALIGN    an unaligned CBO traps
//
// The DUT is the integrated core with its L1 data cache ENABLED
// (`cache_en_i = 1`), because a cache-block operation's whole effect is on a
// cache; the memory model behind the data port is the same one the store checks
// read back from, so "the block reached memory" is a statement about the model,
// not about the cache's own counters. The retired-instruction stream, the
// cache's PMU counters and the exception ports are the evidence.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <deque>
#include <string>
#include <utility>
#include <vector>

#include "Vmosaic_core_tb.h"
#include "mem_ref.h"
#include "memory_model.h"
#include "sim_common.h"

namespace {

struct Failure {
  std::string what;
};

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw Failure{where + ": " + detail};
}

std::string U64(uint64_t value) { return mosaic::Hex(value); }
std::string Dec(uint64_t value) { return std::to_string(value); }

// ------------------------------------------------------------- encoders
constexpr uint32_t kMiscMem = 0x0F;  // 0001111
constexpr uint32_t kOpImm   = 0x13;  // 0010011
constexpr uint32_t kLui     = 0x37;  // 0110111
constexpr uint32_t kOp      = 0x33;  // 0110011
constexpr uint32_t kLoad    = 0x03;  // 0000011
constexpr uint32_t kStore   = 0x23;  // 0100011
constexpr uint32_t kSystem  = 0x73;  // 1110011
constexpr uint32_t kEcall   = 0x00000073u;
constexpr uint32_t kPark    = 0x0000006Fu;  // jal x0, 0
constexpr uint32_t kWfi     = 0x10500073u;

// The handler every program installs in mtvec: the skip recovery. It reads the
// trapping PC, skips one 32-bit instruction and returns -- the recovery the
// reserved-encoding runs use to continue to the program's own exit protocol.
constexpr uint64_t kExcEcallM            = 11;
constexpr uint64_t kHandlerOffset        = 0x400;
constexpr uint32_t kCsrMtvec             = 0x305;
constexpr uint32_t kCsrMepc              = 0x341;
constexpr uint32_t kInsnCsrrsMepc        = 0x34102FF3u;  // csrrs x31, mepc, x0
constexpr uint32_t kInsnAddiMepc4        = 0x004F8F93u;  // addi x31, x31, 4
constexpr uint32_t kInsnCsrwMepc         = 0x341F9073u;  // csrw mepc, x31
constexpr uint32_t kInsnMret             = 0x30200073u;

constexpr uint64_t kTohost = 0x80001000ull;   // MOSAIC_TOHOST

uint32_t R(uint32_t op, uint32_t rd, uint32_t f3, uint32_t rs1, uint32_t rs2,
           uint32_t f7) {
  return op | (rd << 7) | (f3 << 12) | (rs1 << 15) | (rs2 << 20) | (f7 << 25);
}
uint32_t EncAddi(uint32_t rd, uint32_t rs1, int32_t imm) {
  return kOpImm | (rd << 7) | (rs1 << 15) |
         ((static_cast<uint32_t>(imm) & 0xFFFu) << 20);
}
uint32_t EncSlli(uint32_t rd, uint32_t rs1, uint32_t shamt) {
  return kOpImm | (rd << 7) | (1u << 12) | (rs1 << 15) | ((shamt & 0x3Fu) << 20);
}
uint32_t EncSrli(uint32_t rd, uint32_t rs1, uint32_t shamt) {
  return kOpImm | (rd << 7) | (5u << 12) | (rs1 << 15) | ((shamt & 0x3Fu) << 20);
}
uint32_t EncLui(uint32_t rd, uint32_t imm20) {
  return kLui | (rd << 7) | ((imm20 & 0xFFFFFu) << 12);
}
uint32_t EncAdd(uint32_t rd, uint32_t rs1, uint32_t rs2) {
  return R(kOp, rd, 0, rs1, rs2, 0);
}
uint32_t EncOr(uint32_t rd, uint32_t rs1, uint32_t rs2) {
  return R(kOp, rd, 6, rs1, rs2, 0);
}
uint32_t EncLd(uint32_t rd, uint32_t rs1, int32_t imm) {
  return kLoad | (rd << 7) | (3u << 12) | (rs1 << 15) |
         ((static_cast<uint32_t>(imm) & 0xFFFu) << 20);
}
uint32_t EncSd(uint32_t rs2, uint32_t rs1, int32_t imm) {
  const uint32_t u = static_cast<uint32_t>(imm) & 0xFFFu;
  return kStore | (3u << 12) | (rs1 << 15) | (rs2 << 20) |
         ((u & 0x1Fu) << 7) | ((u >> 5) << 25);
}
// Zicbom/Zicboz: opcode MISC-MEM, funct3 010, rd 0, imm[11:5] = 0, and the
// operation in imm[4:0]. `rs2` is the operation code as the encoding names it.
uint32_t EncCbo(uint32_t rs2, uint32_t rs1) {
  return kMiscMem | (2u << 12) | (rs1 << 15) | ((rs2 & 0x1Fu) << 20);
}
// The same encoding with an explicit imm[11:5], for the reserved-encoding
// phases: a non-zero upper immediate is reserved whatever imm[4:0] says.
uint32_t EncCboUpper(uint32_t imm_hi5, uint32_t rs2, uint32_t rs1) {
  return kMiscMem | (2u << 12) | (rs1 << 15) | ((rs2 & 0x1Fu) << 20) |
         ((imm_hi5 & 0x7Fu) << 25);
}
// Zicbop: ORI with rd = 0b00000. cmo.adoc's wave blocks place the hint selector
// in bits 24:20 -- ORI's imm[4:0], named 'PREFETCH.I'/'PREFETCH.R'/'PREFETCH.W'
// there -- and name bits 11:7 'offset[4:0]' (which is rd = 0: the *offset's* low
// five bits, per the note "this field is also interpreted as imm[4:0] like a
// store instruction"). The offset therefore comes from bits 31:25 only and is a
// multiple of 32. Putting the selector in bits 4:0 instead -- a field that is
// the offset for this instruction and rd for ORI -- is the encoding mistake this
// builder exists to avoid.
uint32_t EncPrefetch(uint32_t hint, uint32_t rs1, uint32_t offset_hi5 = 0) {
  return kOpImm | (6u << 12) | (rs1 << 15) | ((hint & 0x1Fu) << 20) |
         ((offset_hi5 & 0x7Fu) << 25);
}
uint32_t EncCsrrw(uint32_t rd, uint32_t csr, uint32_t rs1) {
  return kSystem | (rd << 7) | (1u << 12) | (rs1 << 15) | ((csr & 0xFFFu) << 20);
}
uint32_t EncCsrrs(uint32_t rd, uint32_t csr, uint32_t rs1) {
  return kSystem | (rd << 7) | (2u << 12) | (rs1 << 15) | ((csr & 0xFFFu) << 20);
}
uint32_t EncCsrrc(uint32_t rd, uint32_t csr, uint32_t rs1) {
  return kSystem | (rd << 7) | (3u << 12) | (rs1 << 15) | ((csr & 0xFFFu) << 20);
}

// The CBO operation codes as the encoding names them (imm[4:0]).
constexpr uint32_t kCboInval = 0;   // imm[4:0] = 00000
constexpr uint32_t kCboClean = 1;   // imm[4:0] = 00001
constexpr uint32_t kCboFlush = 2;   // imm[4:0] = 00010
constexpr uint32_t kCboZero  = 4;   // imm[4:0] = 00100

// The architectural exceptions this case requires.
constexpr uint64_t kCauseStoreAccessFault = 7;
constexpr uint64_t kCauseIllegalInsn      = 2;

// The regions the case uses. RAM holds the program (at its base) and every data
// block; 0x2000 and 0x90000000 lie in no region, and 0 is the boot ROM (readable
// and executable, not writable).
constexpr uint64_t kRamBase     = 0x80000000ull;
constexpr uint64_t kRomBase     = 0x00000000ull;
constexpr uint64_t kUnmapped    = 0x90000000ull;
constexpr uint64_t kNoRegion    = 0x00002000ull;
constexpr uint64_t kUartBase    = 0x00100000ull;

// The data blocks, one per scenario, each 64 B aligned and clear of the program.
constexpr uint64_t kLineA     = 0x80001100ull;   // clean
constexpr uint64_t kLineB     = 0x80001140ull;   // flush
constexpr uint64_t kLineC     = 0x80001180ull;   // inval
constexpr uint64_t kLineD     = 0x800011C0ull;   // zero, absent block
constexpr uint64_t kLineE     = 0x80001200ull;   // zero, resident block
constexpr uint64_t kLinePmm   = 0x80001240ull;   // pointer masking
// The block at the end of a page and the first block of the next one. The page
// is deliberately NOT 0x80000000's: 0x80001000 is MOSAIC_TOHOST, and the memory
// model intercepts a write there (that is the exit protocol), so a preload at
// that address never lands and a test data block must not live there.
constexpr uint64_t kPageLast  = 0x80001FC0ull;   // last block of its page
constexpr uint64_t kPageNext  = 0x80002000ull;   // first block of the next page

// ------------------------------------------------------------------ program
// One instruction: its word, a name for failure messages, the register it must
// write (rd < 0 = none) and the value it must write. `store` is what the retire
// event's store flag must say.
struct Insn {
  uint32_t word;
  const char* text;
  int rd = -1;
  uint64_t value = 0;
  bool store = false;
  // False for an instruction that materialises part of a constant: the case
  // checks that it writes its register, not which part of the constant it holds
  // (only the last instruction of the sequence carries the whole value).
  bool check_value = true;
};

struct Prog {
  std::vector<Insn> ins;
  void Emit(uint32_t word, const char* text, int rd = -1, uint64_t value = 0,
            bool store = false, bool check_value = true) {
    ins.push_back(Insn{word, text, rd, value, store, check_value});
  }
  size_t Size() const { return ins.size(); }
};

// Materialise a 32-bit constant in `rd` without depending on how a `lui`
// immediate would sign-extend: lui/addi build the value as the 32-bit constant
// the ISA's own expansion uses, and the two shifts clear the sign extension so
// an address with bit 31 set (every RAM address) is a positive XLEN-bit value.
void EmitConst32(Prog& p, uint32_t rd, uint64_t v, const char* what) {
  if (v < 0x800ull) {
    p.Emit(EncAddi(rd, 0, static_cast<int32_t>(v)), what, static_cast<int>(rd), v);
    return;
  }
  const uint32_t lo12 = static_cast<uint32_t>(v & 0xFFFull);
  const int32_t  lo   = (lo12 >= 0x800u) ? static_cast<int32_t>(lo12) - 0x1000
                                         : static_cast<int32_t>(lo12);
  const uint32_t hi   = static_cast<uint32_t>((v - static_cast<uint64_t>(
                            static_cast<int64_t>(lo))) >> 12);
  const int r = static_cast<int>(rd);
  p.Emit(EncLui(rd, hi), what, r, 0, false, false);
  p.Emit(EncAddi(rd, rd, lo), what, r, 0, false, false);
  p.Emit(EncSlli(rd, rd, 32), what, r, 0, false, false);
  p.Emit(EncSrli(rd, rd, 32), what, r, v);
}

// The same for a full 64-bit constant, using one scratch register.
void EmitConst64(Prog& p, uint32_t rd, uint32_t scratch, uint64_t v,
                 const char* what) {
  if ((v >> 32) == 0) {
    EmitConst32(p, rd, v, what);
    return;
  }
  EmitConst32(p, rd, (v >> 32) & 0xFFFFFFFFull, what);
  p.Emit(EncSlli(rd, rd, 32), what, static_cast<int>(rd), 0, false, false);
  EmitConst32(p, scratch, v & 0xFFFFFFFFull, what);
  p.Emit(EncOr(rd, rd, scratch), what, static_cast<int>(rd), v);
}

// The mtvec install every program starts with: the skip handler's address in
// x10, then the CSR write that points the trap vector at it. The ECALL that
// ends a program, and any illegal-instruction trap, enters there.
void EmitInstallVector(Prog& p, uint64_t reset) {
  EmitConst32(p, 10, reset + kHandlerOffset, "x10 = the handler");
  p.Emit(EncCsrrw(0, kCsrMtvec, 10), "csrw mtvec, x10 (install the vector)");
}

// ------------------------------------------------------------------ memory
struct DataInit {
  uint64_t addr;
  uint64_t value;   // one aligned doubleword
};

struct MemCheck {
  const char* text;
  uint64_t addr;
  uint64_t value;
};

struct CounterCheck {
  const char* text;
  uint64_t got;
  uint64_t want;      // exact
  bool at_least = false;
};

// One retired instruction, read from the retire event bus.
struct Retire {
  uint64_t pc = 0;
  uint64_t seq = 0;
  uint32_t len = 0;
  bool has_rd = false;
  uint32_t rd = 0;
  uint64_t value = 0;
  bool is_trap = false;
  bool is_store = false;
  uint64_t store_addr = 0;
  unsigned store_size = 0;
};

struct TrapRec {
  uint64_t cause = 0;
  uint64_t tval = 0;
  uint64_t epc = 0;
  uint64_t target = 0;
  uint64_t cycle = 0;
};

// A PMU snapshot of the L1D's own events, so "the clean wrote the line back" and
// "the invalidate did not" are statements about the cache, not about timing.
struct Pmu {
  uint32_t txn = 0, hit = 0, miss = 0, refill = 0, wb = 0;
};
Pmu Shift(const Pmu& before, const Pmu& after) {
  Pmu d;
  d.txn = after.txn - before.txn;
  d.hit = after.hit - before.hit;
  d.miss = after.miss - before.miss;
  d.refill = after.refill - before.refill;
  d.wb = after.wb - before.wb;
  return d;
}

struct Geometry {
  uint32_t xlen = 0, retire_width = 0, rob_entries = 0, prf_entries = 0;
  uint32_t seq_w = 0;
  uint64_t reset_vector = 0;
};

template <typename Wide>
uint64_t PayloadLane(const Wide& wide, uint32_t lane) {
  return static_cast<uint64_t>(wide[lane * 2]) |
         (static_cast<uint64_t>(wide[lane * 2 + 1]) << 32);
}

// The instruction port: a word fetch and a line-refill beat both ask for the
// bytes at the address and expect them lane 0 upward (the cache path's bridge
// drives the refills as doubleword beats), so the response is the byte window
// the request names.
class Imem {
 public:
  struct Req {
    uint64_t addr = 0;
    uint32_t size = 0;
    uint32_t id = 0;
    uint32_t epoch = 0;
  };
  struct Rsp {
    uint64_t rdata = 0;
    bool fault = false;
    uint32_t id = 0;
    uint32_t epoch = 0;
  };

  Imem(mosaic::MemoryModel* mem, int latency) : mem_(mem), latency_(latency) {}

  void Reset() {
    inflight_.clear();
    ready_.clear();
    accepted_ = 0;
  }
  bool HasResponse() const { return !ready_.empty(); }
  const Rsp& CurrentResponse() const { return ready_.front(); }
  void PopResponse() { ready_.pop_front(); }
  uint64_t accepted() const { return accepted_; }

  void Accept(const Req& req) {
    ++accepted_;
    Rsp rsp;
    rsp.id = req.id;
    rsp.epoch = req.epoch;
    const unsigned nbytes = 1u << (req.size & 0x7u);
    for (unsigned i = 0; i < nbytes && i < 8; i++) {
      uint64_t byte = 0;
      if (mem_->Read(req.addr + i, 1, &byte) != mosaic::AccessStatus::kOk) {
        rsp.fault = true;
        break;
      }
      rsp.rdata |= (byte & 0xffull) << (8 * i);
    }
    inflight_.push_back(Entry{rsp, latency_});
  }
  void Advance() {
    for (size_t i = 0; i < inflight_.size();) {
      if (--inflight_[i].left <= 0) {
        ready_.push_back(inflight_[i].rsp);
        inflight_.erase(inflight_.begin() + static_cast<long>(i));
      } else {
        ++i;
      }
    }
  }

 private:
  struct Entry {
    Rsp rsp;
    int left = 0;
  };
  mosaic::MemoryModel* mem_;
  int latency_;
  int accepted_ = 0;
  std::deque<Entry> inflight_;
  std::deque<Rsp> ready_;
};

// ============================================================================
// The machine: one run of one program through the integrated core.
// ============================================================================
class Machine {
 public:
  Machine(Vmosaic_core_tb* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep,
          const Geometry& g, mosaic::MemoryModel* mem, uint64_t window)
      : dut_(dut), clk_(clk), reporter_(rep), g_(g), mem_(mem), imem_(mem, 1),
        dmem_(mem, 1), window_(window) {}

  void Cycle(bool rst) {
    dut_->rst = rst ? 1 : 0;
    dut_->fab_dyn_i = 0;
    dut_->cache_en_i = 1;      // the L1 data cache is the subject of this case
    dut_->loc_llb_en_i = 0;
    dut_->loc_pf_en_i = 0;
    dut_->loc_pf_conf_thresh_i = 0;
    dut_->loc_snoop_all_i = 0;
    dut_->lane_quota_req_i = 0;
    dut_->lane_quota_val_i = 0;
    dut_->vec_coalesce_dis_i = 1;

    dut_->imem_req_ready_i = rst ? 0 : 1;
    if (!rst && imem_.HasResponse()) {
      const Imem::Rsp& r = imem_.CurrentResponse();
      dut_->imem_rsp_valid_i = 1;
      dut_->imem_rsp_rdata_i = r.rdata;
      dut_->imem_rsp_fault_i = r.fault ? 1 : 0;
      dut_->imem_rsp_id_i = r.id;
      dut_->imem_rsp_epoch_i = r.epoch;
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
      const mosaic_ref::DataMem::Rsp& r = dmem_.CurrentResponse();
      dut_->dmem_rsp_valid_i = 1;
      dut_->dmem_rsp_rdata_i = r.rdata;
      dut_->dmem_rsp_fault_i = r.fault ? 1 : 0;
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
    dut_->irq_soft_i = 0;
    dut_->irq_timer_i = 0;
    dut_->irq_ext_i = 0;
    dut_->mtime_i = 0;
    dut_->ext_write_valid_i = 0;
    dut_->ext_write_addr_i = 0;
    dut_->ext_write_bytes_i = 0;
    dut_->cb_cpu_req_valid_i = 0;
    dut_->cb_cpu_req_we_i = 0;
    dut_->cb_cpu_req_addr_i = 0;
    dut_->cb_cpu_req_size_i = 0;
    dut_->cb_cpu_req_wstrb_i = 0;
    dut_->cb_cpu_req_wdata_i = 0;
    dut_->cb_cpu_req_amo_i = 0;
    dut_->cb_flush_i = 0;
    dut_->cb_mem_req_ready_i = 0;
    dut_->cb_mem_rsp_valid_i = 0;
    dut_->cb_mem_rsp_rdata_i = 0;
    dut_->cb_mem_rsp_fault_i = 0;
    dut_->cb_dbg_index_i = 0;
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
      Imem::Req r;
      r.addr = dut_->imem_req_addr_o;
      r.size = static_cast<uint32_t>(dut_->imem_req_size_o);
      r.id = static_cast<uint32_t>(dut_->imem_req_id_o);
      r.epoch = static_cast<uint32_t>(dut_->imem_req_epoch_o);
      imem_.Accept(r);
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
    // The first trap entry ends the recorded story: everything the driver
    // checks about the retire stream is the program's own execution, and the
    // handler that runs after the trap is the termination protocol (its effect
    // is asserted on the trap port and, for the exit-protocol runs, in memory).
    if (traps_.empty() && dut_->o_trap_valid_o != 0) {
      TrapRec t;
      t.cause = dut_->o_trap_cause_o;
      t.tval = dut_->o_trap_tval_o;
      t.epc = dut_->o_trap_epc_o;
      t.target = dut_->o_trap_target_o;
      t.cycle = cycles_;
      traps_.push_back(t);
    }
    const bool sealed = !traps_.empty();
    if (!sealed) {
      Check("the retire counter equals the event stream published so far",
            dut_->o_commit_o == static_cast<uint32_t>(retires_.size()),
            "counter=" + Dec(dut_->o_commit_o) + " events=" + Dec(retires_.size()));
    }
    if (!sealed) {
      const uint32_t mask = static_cast<uint32_t>(dut_->ev_valid_o);
      for (uint32_t lane = 0; lane < g_.retire_width && lane < 32; lane++) {
        if ((mask & (1u << lane)) == 0) continue;
        Retire e;
        e.seq = mosaic::PackedField(dut_->ev_seq_o, lane, g_.seq_w);
        e.pc = PayloadLane(dut_->ev_pc_o, lane);
        e.len = static_cast<uint32_t>(mosaic::PackedField(dut_->ev_len_o, lane, 3));
        e.has_rd = mosaic::PackedField(dut_->ev_reg_we_o, lane, 1) != 0;
        e.rd = static_cast<uint32_t>(mosaic::PackedField(dut_->ev_rd_o, lane, 5));
        e.value = PayloadLane(dut_->ev_value_o, lane);
        e.is_trap = mosaic::PackedField(dut_->ev_trap_o, lane, 1) != 0;
        e.is_store = mosaic::PackedField(dut_->ev_store_o, lane, 1) != 0;
        e.store_addr = PayloadLane(dut_->ev_store_addr_o, lane);
        e.store_size = static_cast<unsigned>(
            mosaic::PackedField(dut_->ev_store_size_o, lane, 3));
        if (e.is_trap) {
          // A trapping lane publishes the exception payload; the trap pulse
          // carries the same cause and tval, and the case checks both.
          trap_events_.push_back(e);
        } else {
          retires_.push_back(e);
        }
      }
    }
    const bool progressed = dut_->o_commit_o != last_commit_ ||
                            dut_->o_trap_valid_o != 0 ||
                            dut_->o_dbg_alloc_ctr_o != last_alloc_;
    last_commit_ = dut_->o_commit_o;
    last_alloc_ = dut_->o_dbg_alloc_ctr_o;
    if (progressed) last_progress_ = cycles_;
  }

  // ------------------------------------------------------------ driving
  void Reset() {
    retires_.clear();
    trap_events_.clear();
    traps_.clear();
    cycles_ = 0;
    last_commit_ = 0;
    last_alloc_ = 0;
    last_progress_ = 0;
    imem_.Reset();
    dmem_.Reset();
    for (int i = 0; i < kResetCycles; i++) Cycle(true);
  }

  // Run until the run's story is over -- the program's terminating ECALL trap
  // (StopOnTrap), or the handler's exit-protocol store (StopOnExit) -- or the
  // window runs out. A stall is a failure, not a slow pass.
  void Run() {
    while (cycles_ < window_) {
      if (stop_on_trap_ && !traps_.empty()) break;
      if (stop_on_exit_ && mem_->finished()) break;
      if (cycles_ - last_progress_ > kStallCycles) {
        Fail(phase_ + " at cycle " + Dec(cycles_),
             "stalled: " + Diagnose());
      }
      Cycle(false);
    }
    if (cycles_ >= window_) {
      Fail(phase_, "the run did not finish within " + Dec(window_) +
                       " cycles: " + Diagnose());
    }
  }

  // Let the store queue drain after the machine has stopped, then read memory.
  void Drain() {
    for (int i = 0; i < kDrainCycles; i++) Cycle(false);
  }

  void LoadProgram(const Prog& p) {
    bytes_.clear();
    bytes_.reserve(p.ins.size() * 4);
    for (const Insn& i : p.ins) {
      bytes_.push_back(static_cast<uint8_t>(i.word & 0xFF));
      bytes_.push_back(static_cast<uint8_t>((i.word >> 8) & 0xFF));
      bytes_.push_back(static_cast<uint8_t>((i.word >> 16) & 0xFF));
      bytes_.push_back(static_cast<uint8_t>((i.word >> 24) & 0xFF));
    }
    for (size_t i = 0; i < bytes_.size(); i++) {
      if (mem_->Write(g_.reset_vector + i, 1, bytes_[i]) !=
          mosaic::AccessStatus::kOk) {
        Fail("loading the program", "byte " + Dec(i) + " could not be written");
      }
    }
    // After the program, ECALL words: the first one is the program's
    // architectural end -- the machine-mode environment-call exception into the
    // installed handler -- and it is not part of the program, so `p.Size()` is
    // exactly the number of instructions that must retire before the trap.
    for (int i = 0; i < kFillerWords; i++) {
      if (mem_->Write(g_.reset_vector + bytes_.size() +
                          4ull * static_cast<uint64_t>(i),
                      4, kEcall) != mosaic::AccessStatus::kOk) {
        Fail("writing the terminating ECALL", "word " + Dec(i));
      }
    }
    // The handler every program installs in mtvec: the skip recovery, which
    // the reserved-encoding runs use to continue to the exit protocol.
    const uint32_t handler[4] = {kInsnCsrrsMepc, kInsnAddiMepc4, kInsnCsrwMepc,
                                 kInsnMret};
    for (int i = 0; i < 4; i++) {
      if (mem_->Write(g_.reset_vector + kHandlerOffset + 4ull * i, 4,
                      handler[i]) != mosaic::AccessStatus::kOk) {
        Fail("writing the handler", "word " + Dec(i));
      }
    }
  }

  void InitData(const std::vector<DataInit>& data) {
    for (const DataInit& d : data) {
      const mosaic::AccessStatus st = mem_->Write(d.addr, 8, d.value);
      if (st != mosaic::AccessStatus::kOk) {
        Fail("preloading data", "[" + U64(d.addr) + "]: " +
                                    mosaic::AccessStatusName(st));
      }
    }
  }

  Pmu Snapshot() const {
    Pmu p;
    p.txn = dut_->o_pmu_dcache_txn_ctr_o;
    p.hit = dut_->o_pmu_dcache_hit_ctr_o;
    p.miss = dut_->o_pmu_dcache_miss_ctr_o;
    p.refill = dut_->o_pmu_dcache_refill_ctr_o;
    p.wb = dut_->o_pmu_dcache_wb_ctr_o;
    return p;
  }

  // ------------------------------------------------------------ checking
  void Check(const std::string& what, bool ok, const std::string& detail) {
    reporter_->Check(ok, what + (ok ? "" : " -- " + detail));
    if (!ok) Fail(what, detail);
  }

  // Every instruction of the program retires in order, at its own PC, with the
  // value the program says; the CBO macros are store-class and carry the
  // operation in their store size (4..7), which is the evidence that the decode
  // produced a cache-block operation rather than an ordinary store.
  void ExpectRetires(const Prog& p) {
    Check("no fault lane among the program's retirements",
          trap_events_.empty(),
          "fault lanes=" + Dec(trap_events_.size()) + " -- " + Diagnose());
    Check("every instruction retires, and nothing else", retires_.size() == p.Size(),
          "retired=" + Dec(retires_.size()) + " expected=" + Dec(p.Size()) +
              " -- " + Diagnose());
    for (size_t i = 0; i < p.Size() && i < retires_.size(); i++) {
      const Retire& e = retires_[i];
      const Insn& want = p.ins[i];
      const uint64_t want_pc = g_.reset_vector + 4ull * i;
      const std::string label = std::string(want.text) + " (retire " + Dec(i) + ")";
      Check(label + " retires at its own PC", e.pc == want_pc,
            "pc=" + U64(e.pc) + " expected " + U64(want_pc));
      Check(label + " is 4 bytes long", e.len == 4, "len=" + Dec(e.len));
      Check(label + (want.rd > 0 ? " writes a register" : " writes no register"),
            e.has_rd == (want.rd > 0),
            "has_rd=" + Dec(e.has_rd) + " expected " + Dec(want.rd > 0));
      if (want.rd > 0) {
        Check(label + " writes x" + Dec(want.rd),
              e.rd == static_cast<uint32_t>(want.rd),
              "rd=x" + Dec(e.rd) + " expected x" + Dec(want.rd));
        if (want.check_value) {
          Check(label + " carries the value the program computes",
                e.value == want.value,
                "x" + Dec(want.rd) + "=" + U64(e.value) + " expected " +
                    U64(want.value));
        }
      }
      Check(label + (want.store ? " retires as a store" : " retires as a non-store"),
            e.is_store == want.store,
            "store=" + Dec(e.is_store) + " expected " + Dec(want.store));
      if ((want.word & 0x7Fu) == kMiscMem) {
        // The evidence that the decode produced a cache-block operation rather
        // than an ordinary store: the operation rides in the store size.
        Check(label +
                  " carries a cache-block operation code (4..7) in its store size",
              e.store_size >= 4 && e.store_size <= 7,
              "store_size=" + Dec(e.store_size));
      }
    }
  }

  // The program's own end: the ECALL filler raises the machine-mode
  // environment-call exception into the handler the program installed.
  void ExpectTerminatingEcall(const Prog& p) {
    Check("the program ends in exactly one trap, the terminating ECALL",
          traps_.size() == 1,
          "traps=" + Dec(traps_.size()) + " -- " + Diagnose());
    if (traps_.empty()) return;
    const TrapRec& t = traps_.front();
    const uint64_t ecall_pc = g_.reset_vector + 4ull * p.Size();
    Check("the terminating trap is the machine-mode environment call",
          t.cause == kExcEcallM,
          "cause=" + Dec(t.cause) + " expected " + Dec(kExcEcallM));
    Check("the ECALL trap names the ECALL's own PC", t.epc == ecall_pc,
          "epc=" + U64(t.epc) + " expected " + U64(ecall_pc));
    Check("an environment call carries no trap value", t.tval == 0,
          "tval=" + U64(t.tval));
    Check("the trap enters at the handler the program installed",
          t.target == g_.reset_vector + kHandlerOffset,
          "target=" + U64(t.target) + " expected " +
              U64(g_.reset_vector + kHandlerOffset));
    Check("no illegal allocation in the run", dut_->o_illegal_o == 0,
          "illegal=" + Dec(dut_->o_illegal_o));
  }

  void ExpectMem(const std::vector<MemCheck>& checks) {
    for (const MemCheck& c : checks) {
      uint64_t got = 0;
      const mosaic::AccessStatus st = mem_->Read(c.addr, 8, &got);
      Check(std::string(c.text) + ": memory[" + U64(c.addr) + "]",
            st == mosaic::AccessStatus::kOk && got == c.value,
            "got " + U64(got) + " expected " + U64(c.value) + " (" +
                mosaic::AccessStatusName(st) + ")");
    }
  }

  void ExpectCounters(const std::vector<CounterCheck>& checks) {
    for (const CounterCheck& c : checks) {
      const bool ok = c.at_least ? (c.got >= c.want) : (c.got == c.want);
      Check(std::string(c.text), ok,
            "got " + Dec(c.got) + (c.at_least ? " expected at least " : " expected ") +
                Dec(c.want));
    }
  }

  std::string Diagnose() const {
    return "head_pc=" + U64(dut_->o_dbg_head_pc_o) +
           " retired=" + Dec(dut_->o_commit_o) +
           " allocated=" + Dec(dut_->o_dbg_alloc_ctr_o) +
           " occupied=" + Dec(dut_->o_rob_occupied_o) +
           " traps=" + Dec(traps_.size()) +
           " illegal=" + Dec(dut_->o_illegal_o) +
           " last_progress=cycle " + Dec(last_progress_);
  }

  // ------------------------------------------------------------ accessors
  size_t retired() const { return retires_.size(); }
  const std::vector<Retire>& retires() const { return retires_; }
  const std::vector<TrapRec>& traps() const { return traps_; }
  void StopOnTrap() { stop_on_trap_ = true; }
  void StopOnExit() { stop_on_exit_ = true; }
  void SetPhase(const std::string& p) { phase_ = p; }
  uint64_t DmemAccepted() const { return dmem_.accepted(); }
  uint64_t ImemAccepted() const { return imem_.accepted(); }

 private:
  static constexpr int kResetCycles = 8;
  static constexpr int kDrainCycles = 200;
  static constexpr int kFillerWords = 64;
  static constexpr uint64_t kStallCycles = 4000;

  Vmosaic_core_tb* dut_;
  mosaic::ClockDriver* clk_;
  mosaic::Reporter* reporter_;
  Geometry g_;
  mosaic::MemoryModel* mem_;
  Imem imem_;
  mosaic_ref::DataMem dmem_;
  mosaic::BusResetGate bus_reset_;
  uint64_t window_;
  uint64_t cycles_ = 0;
  uint64_t last_commit_ = 0;
  uint64_t last_alloc_ = 0;
  uint64_t last_progress_ = 0;
  bool stop_on_trap_ = false;
  bool stop_on_exit_ = false;
  std::string phase_ = "run";
  std::vector<uint8_t> bytes_;
  std::vector<Retire> retires_;
  std::vector<Retire> trap_events_;
  std::vector<TrapRec> traps_;
};

// ============================================================================
// The scenarios
// ============================================================================
constexpr uint64_t kWindow = 40000;

// cbo.clean: the copy is written back and KEPT, so the load after it hits the
// same line and reads the stored value, and exactly one miss was taken.
void ScenarioClean(Vmosaic_core_tb* dut, mosaic::ClockDriver* clk,
                   mosaic::Reporter* rep, const Geometry& g,
                   mosaic::MemoryModel* mem) {
  Machine m(dut, clk, rep, g, mem, kWindow);
  m.SetPhase("cbo.clean");
  m.InitData({{kLineA + 0, 0x0102030405060708ull},
              {kLineA + 8, 0x1111111111111111ull}});
  Prog p;
  EmitInstallVector(p, g.reset_vector);
  EmitConst32(p, 9, kLineA, "x9 = the block");
  p.Emit(EncLd(10, 9, 0), "ld x10, 0(x9)  (refill the line)", 10,
         0x0102030405060708ull);
  EmitConst64(p, 11, 12, 0x1122334455667788ull, "x11 = the stored value");
  p.Emit(EncSd(11, 9, 0), "sd x11, 0(x9)  (dirty the line)", -1, 0, true);
  p.Emit(EncCbo(kCboClean, 9), "cbo.clean 0(x9)", -1, 0, true);
  p.Emit(EncLd(13, 9, 0), "ld x13, 0(x9)  (must HIT the kept copy)", 13,
         0x1122334455667788ull);
  m.LoadProgram(p);
  m.StopOnTrap();
  m.Reset();
  // The PMU counters are cleared by reset, so the baseline is taken after it.
  const Pmu before = m.Snapshot();
  m.Run();
  const Pmu d = Shift(before, m.Snapshot());
  m.Drain();
  m.ExpectRetires(p);
  m.ExpectTerminatingEcall(p);
  m.ExpectMem({{"the clean wrote the modified block back", kLineA + 0,
                0x1122334455667788ull},
               {"the rest of the block is untouched", kLineA + 8,
                0x1111111111111111ull}});
  m.ExpectCounters({
      {"the clean performed exactly one write transfer", d.wb, 1, false},
      {"only the first load missed: the clean kept the copy", d.miss, 1, false},
      {"the store and the load after the clean hit the kept copy", d.hit, 2,
       true},
  });
}

// cbo.flush: the copy is written back and dropped, so the load after it misses
// and refills -- from memory, which now holds the stored value.
void ScenarioFlush(Vmosaic_core_tb* dut, mosaic::ClockDriver* clk,
                   mosaic::Reporter* rep, const Geometry& g,
                   mosaic::MemoryModel* mem) {
  Machine m(dut, clk, rep, g, mem, kWindow);
  m.SetPhase("cbo.flush");
  m.InitData({{kLineB + 0, 0x2222222222222222ull}});
  Prog p;
  EmitInstallVector(p, g.reset_vector);
  EmitConst32(p, 9, kLineB, "x9 = the block");
  p.Emit(EncLd(10, 9, 0), "ld x10, 0(x9)", 10, 0x2222222222222222ull);
  EmitConst64(p, 11, 12, 0x8877665544332211ull, "x11 = the stored value");
  p.Emit(EncSd(11, 9, 0), "sd x11, 0(x9)", -1, 0, true);
  p.Emit(EncCbo(kCboFlush, 9), "cbo.flush 0(x9)", -1, 0, true);
  p.Emit(EncLd(13, 9, 0), "ld x13, 0(x9)  (must MISS and refill)", 13,
         0x8877665544332211ull);
  m.LoadProgram(p);
  m.StopOnTrap();
  m.Reset();
  // The PMU counters are cleared by reset, so the baseline is taken after it.
  const Pmu before = m.Snapshot();
  m.Run();
  const Pmu d = Shift(before, m.Snapshot());
  m.Drain();
  m.ExpectRetires(p);
  m.ExpectTerminatingEcall(p);
  m.ExpectMem({{"the flush wrote the modified block back", kLineB + 0,
                0x8877665544332211ull}});
  m.ExpectCounters({
      {"the flush performed exactly one write transfer", d.wb, 1, false},
      {"both loads missed: the flush dropped the copy", d.miss, 2, false},
  });
}

// cbo.inval: the modified copy is DROPPED with no write transfer, so memory
// still holds what it held and the load after it misses and refills that value.
// The address is not block-aligned: cmo.adoc's norm:no_addr_misaligned_excep
// makes a CMO operate on the block that contains the address.
void ScenarioInval(Vmosaic_core_tb* dut, mosaic::ClockDriver* clk,
                   mosaic::Reporter* rep, const Geometry& g,
                   mosaic::MemoryModel* mem) {
  Machine m(dut, clk, rep, g, mem, kWindow);
  m.SetPhase("cbo.inval");
  m.InitData({{kLineC + 0, 0x3333333333333333ull},
              {kLineC + 8, 0x4444444444444444ull}});
  Prog p;
  EmitInstallVector(p, g.reset_vector);
  EmitConst32(p, 9, kLineC, "x9 = the block");
  // A *second* base register holds an address that is not block-aligned (the
  // block's byte 5): the operation must still name the whole block x9 points at.
  EmitConst32(p, 14, kLineC + 5, "x14 = the block + 5 (not block-aligned)");
  p.Emit(EncLd(10, 9, 0), "ld x10, 0(x9)", 10, 0x3333333333333333ull);
  EmitConst64(p, 11, 12, 0xAABBCCDDEEFF0011ull, "x11 = the stored value");
  p.Emit(EncSd(11, 9, 8), "sd x11, 8(x9)  (dirty the line)", -1, 0, true);
  p.Emit(EncCbo(kCboInval, 14), "cbo.inval 0(x14)  (not block-aligned)", -1, 0,
         true);
  p.Emit(EncLd(13, 9, 8), "ld x13, 8(x9)  (miss: the copy is gone)", 13,
         0x4444444444444444ull);
  m.LoadProgram(p);
  m.StopOnTrap();
  m.Reset();
  // The PMU counters are cleared by reset, so the baseline is taken after it.
  const Pmu before = m.Snapshot();
  m.Run();
  const Pmu d = Shift(before, m.Snapshot());
  m.Drain();
  m.ExpectRetires(p);
  m.ExpectTerminatingEcall(p);
  m.ExpectMem({{"the invalidate performed no write transfer: memory still holds "
                "the preload",
                kLineC + 8, 0x4444444444444444ull}});
  m.ExpectCounters({
      {"the invalidate performed no write transfer", d.wb, 0, false},
      {"both loads missed: the invalidate dropped the copy", d.miss, 2, false},
  });
}

// cbo.zero on a block that is not cached: the zeros must reach memory anyway.
void ScenarioZeroAbsent(Vmosaic_core_tb* dut, mosaic::ClockDriver* clk,
                        mosaic::Reporter* rep, const Geometry& g,
                        mosaic::MemoryModel* mem) {
  Machine m(dut, clk, rep, g, mem, kWindow);
  m.SetPhase("cbo.zero (absent)");
  std::vector<DataInit> data;
  for (int i = 0; i < 8; i++) {
    data.push_back({kLineD + 8ull * static_cast<uint64_t>(i),
                    0x0101010101010101ull * static_cast<uint64_t>(i + 1)});
  }
  m.InitData(data);
  Prog p;
  EmitInstallVector(p, g.reset_vector);
  EmitConst32(p, 9, kLineD, "x9 = the block");
  p.Emit(EncCbo(kCboZero, 9), "cbo.zero 0(x9)  (the block is not cached)", -1, 0,
         true);
  p.Emit(EncLd(10, 9, 0), "ld x10, 0(x9)", 10, 0);
  p.Emit(EncLd(11, 9, 56), "ld x11, 56(x9)", 11, 0);
  m.LoadProgram(p);
  m.StopOnTrap();
  m.Reset();
  // The PMU counters are cleared by reset, so the baseline is taken after it.
  const Pmu before = m.Snapshot();
  m.Run();
  const Pmu d = Shift(before, m.Snapshot());
  m.Drain();
  m.ExpectRetires(p);
  m.ExpectTerminatingEcall(p);
  std::vector<MemCheck> checks;
  for (int i = 0; i < 8; i++) {
    checks.push_back({"cbo.zero zeroed the whole block",
                      kLineD + 8ull * static_cast<uint64_t>(i), 0});
  }
  m.ExpectMem(checks);
  m.ExpectCounters({
      {"no write-back was needed: the block was not cached", d.wb, 0, false},
  });
}

// cbo.zero on a block that IS cached and dirty: the line is zeroed in place and
// dirtied, and a flush then writes the zeros back.
void ScenarioZeroResident(Vmosaic_core_tb* dut, mosaic::ClockDriver* clk,
                          mosaic::Reporter* rep, const Geometry& g,
                          mosaic::MemoryModel* mem) {
  Machine m(dut, clk, rep, g, mem, kWindow);
  m.SetPhase("cbo.zero (resident)");
  std::vector<DataInit> data;
  for (int i = 0; i < 8; i++) {
    data.push_back({kLineE + 8ull * static_cast<uint64_t>(i),
                    0x0202020202020202ull * static_cast<uint64_t>(i + 1)});
  }
  m.InitData(data);
  Prog p;
  EmitInstallVector(p, g.reset_vector);
  EmitConst32(p, 9, kLineE, "x9 = the block");
  p.Emit(EncLd(10, 9, 0), "ld x10, 0(x9)  (make the block resident)", 10,
         0x0202020202020202ull);
  p.Emit(EncCbo(kCboZero, 9), "cbo.zero 0(x9)", -1, 0, true);
  p.Emit(EncLd(11, 9, 0), "ld x11, 0(x9)  (the cached line is zero)", 11, 0);
  p.Emit(EncLd(15, 9, 8), "ld x15, 8(x9)  (the whole line is zero)", 15, 0);
  p.Emit(EncLd(16, 9, 56), "ld x16, 56(x9)  (the last word too)", 16, 0);
  p.Emit(EncCbo(kCboFlush, 9), "cbo.flush 0(x9)  (force the zeros back)", -1, 0,
         true);
  m.LoadProgram(p);
  m.StopOnTrap();
  m.Reset();
  // The PMU counters are cleared by reset, so the baseline is taken after it.
  const Pmu before = m.Snapshot();
  m.Run();
  const Pmu d = Shift(before, m.Snapshot());
  m.Drain();
  m.ExpectRetires(p);
  m.ExpectTerminatingEcall(p);
  std::vector<MemCheck> checks;
  for (int i = 0; i < 8; i++) {
    checks.push_back({"cbo.zero's zeros reached memory",
                      kLineE + 8ull * static_cast<uint64_t>(i), 0});
  }
  m.ExpectMem(checks);
  m.ExpectCounters({
      {"the zeroed line stayed in the cache: only the first load missed",
       d.miss, 1, false},
  });
}

// The block boundary: a CBO whose address is the last byte of a page still
// names the block inside that page, and a CBO whose address is not
// block-aligned still names the whole block that contains it.
void ScenarioPageBoundary(Vmosaic_core_tb* dut, mosaic::ClockDriver* clk,
                          mosaic::Reporter* rep, const Geometry& g,
                          mosaic::MemoryModel* mem) {
  Machine m(dut, clk, rep, g, mem, kWindow);
  m.SetPhase("block/page boundary");
  m.InitData({{kPageLast + 0, 0x9999999999999999ull},
              {kPageNext + 0, 0xAAAAAAAAAAAAAAAAull},
              {kPageNext + 8, 0xBBBBBBBBBBBBBBBBull}});
  Prog p;
  EmitInstallVector(p, g.reset_vector);
  EmitConst32(p, 9, kPageLast, "x9 = the last block of the page");
  // The block's own last byte: the CBO must still name the block x9 points at.
  EmitConst32(p, 14, kPageLast + 0x3Full, "x14 = the block's last byte");
  p.Emit(EncLd(10, 9, 0), "ld x10, 0(x9)", 10, 0x9999999999999999ull);
  EmitConst64(p, 11, 12, 0x1234567812345678ull, "x11 = the stored value");
  p.Emit(EncSd(11, 9, 0), "sd x11, 0(x9)", -1, 0, true);
  p.Emit(EncCbo(kCboZero, 14), "cbo.zero 0(x14)  (the block's last byte)", -1, 0,
         true);
  p.Emit(EncCbo(kCboFlush, 9), "cbo.flush 0(x9)", -1, 0, true);
  p.Emit(EncLd(13, 9, 0), "ld x13, 0(x9)  (the block is zero and gone)", 13, 0);
  EmitConst32(p, 14, kPageNext, "x14 = the first block of the next page");
  p.Emit(EncLd(15, 14, 0), "ld x15, 0(x14)", 15, 0xAAAAAAAAAAAAAAAAull);
  m.LoadProgram(p);
  m.StopOnTrap();
  m.Reset();
  m.Run();
  m.Drain();
  m.ExpectRetires(p);
  m.ExpectTerminatingEcall(p);
  m.ExpectMem({{"the page-boundary address acted on its own page's block",
                kPageLast + 0, 0},
               {"the next page's block is untouched", kPageNext + 0,
                0xAAAAAAAAAAAAAAAAull},
               {"the next page's second word is untouched", kPageNext + 8,
                0xBBBBBBBBBBBBBBBBull}});
}

// A CBO at an address permitted to a store must NOT fault: a device region is
// writable, and there is no cached copy of it, so the management operations are
// the permitted no-op -- and they must not poke the device.
void ScenarioDeviceNoFault(Vmosaic_core_tb* dut, mosaic::ClockDriver* clk,
                           mosaic::Reporter* rep, const Geometry& g,
                           mosaic::MemoryModel* mem) {
  Machine m(dut, clk, rep, g, mem, kWindow);
  m.SetPhase("cbo on a device region");
  Prog p;
  EmitInstallVector(p, g.reset_vector);
  EmitConst32(p, 9, kUartBase, "x9 = the UART region");
  p.Emit(EncCbo(kCboInval, 9), "cbo.inval 0(x9)  (a device: permitted, no-op)",
         -1, 0, true);
  p.Emit(EncCbo(kCboClean, 9), "cbo.clean 8(x9)", -1, 0, true);
  p.Emit(EncCbo(kCboFlush, 9), "cbo.flush 16(x9)", -1, 0, true);
  m.LoadProgram(p);
  m.StopOnTrap();
  const size_t dev_before = mem->device_events().size();
  const uint64_t faults_before = mem->access_fault_count();
  m.Reset();
  // The PMU counters are cleared by reset, so the baseline is taken after it.
  const Pmu before = m.Snapshot();
  m.Run();
  const Pmu d = Shift(before, m.Snapshot());
  m.Drain();
  m.ExpectRetires(p);
  m.ExpectTerminatingEcall(p);
  m.ExpectCounters({
      {"a CBO on an uncached device region performs no write transfer", d.wb, 0,
       false},
      {"a CBO on an uncached device region reaches memory not once", d.txn, 0,
       false},
  });
  // "shall not access any caches or memory": the device sees nothing, the model
  // refuses nothing, and the no-op management operations leave no trace.
  m.Check("a CBO on a device region performs no device access",
          mem->device_events().size() == dev_before,
          "device events=" + Dec(mem->device_events().size()) + " before=" +
              Dec(dev_before));
  m.Check("a CBO on a device region raises no access fault",
          mem->access_fault_count() == faults_before,
          "model access faults=" + Dec(mem->access_fault_count()));
}

// The prefetch hints: legal, retired, write nothing, fault nothing and touch no
// memory -- including at a device address and at an address in no region.
void ScenarioPrefetch(Vmosaic_core_tb* dut, mosaic::ClockDriver* clk,
                      mosaic::Reporter* rep, const Geometry& g,
                      mosaic::MemoryModel* mem) {
  Machine m(dut, clk, rep, g, mem, kWindow);
  m.SetPhase("prefetch hints");
  m.InitData({{kLineA + 0, 0x0BADC0DE0BADC0DEull}});
  Prog p;
  EmitInstallVector(p, g.reset_vector);
  EmitConst32(p, 9, kLineA, "x9 = a RAM block");
  p.Emit(EncPrefetch(0, 9), "prefetch.i 0(x9)");            // PREFETCH.I
  p.Emit(EncPrefetch(1, 9, 1), "prefetch.r 32(x9)");        // PREFETCH.R
  p.Emit(EncPrefetch(3, 9, 2), "prefetch.w 64(x9)");        // PREFETCH.W
  EmitConst32(p, 5, kUartBase, "x5 = a device address");
  p.Emit(EncPrefetch(0, 5), "prefetch.i 0(x5)  (a device: no access, no fault)");
  EmitConst32(p, 6, kUnmapped, "x6 = an address in no region");
  p.Emit(EncPrefetch(1, 6), "prefetch.r 0(x6)  (no region: no fault)");
  EmitConst32(p, 7, kNoRegion, "x7 = an address in no region");
  p.Emit(EncPrefetch(3, 7), "prefetch.w 0(x7)");
  // The reserved *selector* values are not prefetches, but they are still ORI
  // with rd = x0, which the base ISA defines as a HINT: legal, and a no-op here.
  p.Emit(EncPrefetch(2, 9), "ori x0, x9, 2  (a reserved prefetch point, a hint)");
  p.Emit(EncPrefetch(31, 9), "ori x0, x9, 31");
  m.LoadProgram(p);
  m.StopOnTrap();
  m.Reset();
  // The PMU counters are cleared by reset, so the baseline is taken after it.
  const Pmu before = m.Snapshot();
  m.Run();
  const Pmu d = Shift(before, m.Snapshot());
  m.Drain();
  m.ExpectRetires(p);
  m.ExpectTerminatingEcall(p);
  m.ExpectCounters({
      {"a prefetch performs no write transfer", d.wb, 0, false},
      {"a prefetch is not a cache transaction", d.txn, 0, false},
      {"a prefetch causes no cache miss", d.miss, 0, false},
  });
  m.ExpectMem({{"a prefetch changes no memory", kLineA + 0,
                0x0BADC0DE0BADC0DEull}});
}

// The pointer-masking transform: a CBO whose rs1 holds a tagged address must
// act on the untagged block. The window in which the tag is ignored is the
// U-mode window MPRV/MPP opens, which is also what makes the transform apply at
// all (Zpm 17.1.2.6 names CMO among the covered accesses).
void ScenarioPointerMasking(Vmosaic_core_tb* dut, mosaic::ClockDriver* clk,
                            mosaic::Reporter* rep, const Geometry& g,
                            mosaic::MemoryModel* mem) {
  Machine m(dut, clk, rep, g, mem, kWindow);
  m.SetPhase("pointer masking");
  m.InitData({{kLinePmm + 0, 0x0FEDCBA987654321ull}});
  Prog p;
  EmitInstallVector(p, g.reset_vector);
  // The CBO runs in a U-mode window with senvcfg.PMM = 2'b10 (PMLEN = 7), so an
  // untagged U-mode access needs a PMP entry that permits it: PMP entry 0 is a
  // 16 KiB NAPOT region at 0x80000000 with R/W/X.
  EmitConst64(p, 28, 29, 0x200007FFull, "x28 = pmpaddr0 (16 KiB NAPOT at RAM)");
  p.Emit(EncCsrrw(0, 0x3B0, 28), "csrw pmpaddr0, x28");
  p.Emit(EncAddi(29, 0, 0x1F), "x29 = pmpcfg0 (R|W|X, NAPOT)", 29, 0x1Full);
  p.Emit(EncCsrrw(0, 0x3A0, 29), "csrw pmpcfg0, x29");
  EmitConst64(p, 27, 26, 0x0000000200000000ull, "x27 = senvcfg.PMM = 10");
  p.Emit(EncCsrrw(0, 0x10A, 27), "csrw senvcfg, x27");
  // The block is made resident BEFORE the U-mode window, so it is the CBO that
  // must drop it.
  EmitConst32(p, 9, kLinePmm, "x9 = the block");
  p.Emit(EncLd(10, 9, 0), "ld x10, 0(x9)  (resident)", 10, 0x0FEDCBA987654321ull);
  // MPRV = 1 with MPP = U: the effective privilege of a data access is U.
  EmitConst32(p, 30, 0x1800ull, "x30 = mstatus.MPP");
  p.Emit(EncCsrrc(0, 0x300, 30), "csrrc x0, mstatus, x30 (MPP = U)");
  EmitConst32(p, 30, 1ull << 17, "x30 = mstatus.MPRV");
  p.Emit(EncCsrrs(0, 0x300, 30), "csrrs x0, mstatus, x30 (MPRV = 1)");
  // The operation's address is tagged; only the transform makes it name the RAM
  // block. A CBO that skipped the transform would name an address in no region
  // and take a store access fault.
  EmitConst64(p, 31, 30, 0xFE00000080001240ull,
              "x31 = the tagged address of the RAM block");
  p.Emit(EncCbo(kCboInval, 31), "cbo.inval 0(x31)  (tagged: the block is masked)",
         -1, 0, true);
  EmitConst32(p, 30, 1ull << 17, "x30 = mstatus.MPRV");
  p.Emit(EncCsrrc(0, 0x300, 30), "csrrc x0, mstatus, x30 (MPRV = 0)");
  p.Emit(EncLd(13, 9, 0), "ld x13, 0(x9)  (must MISS: the block was invalidated)",
         13, 0x0FEDCBA987654321ull);
  m.LoadProgram(p);
  m.StopOnTrap();
  m.Reset();
  // The PMU counters are cleared by reset, so the baseline is taken after it.
  const Pmu before = m.Snapshot();
  m.Run();
  const Pmu d = Shift(before, m.Snapshot());
  m.Drain();
  m.ExpectRetires(p);
  m.ExpectTerminatingEcall(p);
  m.ExpectMem({{"the invalidate performed no write transfer", kLinePmm + 0,
                0x0FEDCBA987654321ull}});
  m.ExpectCounters({
      {"both loads missed: the tagged address named the RAM block", d.miss, 2,
       false},
      {"the invalidate performed no write transfer", d.wb, 0, false},
  });
}

// A reserved CBO encoding is an illegal instruction: it takes a precise
// illegal-instruction exception (cause 2) at its own PC, with its own encoding
// bits in mtval, and nothing retires for it. The program installs the skip
// handler, so the machine recovers -- mepc is advanced past the reserved word
// and MRET returns -- and continues into the program's own exit protocol: the
// TOHOST store the memory model reports is the witness that execution resumed
// after the reserved encoding. The preamble materialises a RAM base for the
// operation's rs1, so a build that legalised the encoding would *execute* it
// (and retire, and take no exception) -- the difference the checks below see.
void ScenarioReserved(Vmosaic_core_tb* dut, mosaic::ClockDriver* clk,
                      mosaic::Reporter* rep, const Geometry& g,
                      mosaic::MemoryModel* mem, uint32_t word,
                      const char* name) {
  Machine m(dut, clk, rep, g, mem, 4000);
  m.SetPhase(std::string("reserved encoding: ") + name);
  Prog p;
  EmitInstallVector(p, g.reset_vector);
  EmitConst32(p, 9, kLineA, "x9 = a RAM block (a legalised encoding would run)");
  const size_t preamble = p.Size();
  const uint64_t rsv_pc = g.reset_vector + 4ull * preamble;
  // The reserved encoding itself...
  p.Emit(word, name, -1, 0, true);
  // ...and, after the handler skips it, the program's own exit protocol.
  EmitConst64(p, 28, 29, kTohost, "x28 = TOHOST");
  EmitConst32(p, 29, 1, "x29 = the pass code");
  p.Emit(EncSd(29, 28, 0), "sd x29, 0(x28)  (the exit protocol)", -1, 0, true);
  p.Emit(EncCbo(kCboClean, 28), "cbo.clean 0(x28)  (write TOHOST back through L1D)",
         -1, 0, true);
  p.Emit(kWfi, "park: wfi", -1, 0, false);
  m.LoadProgram(p);
  if (mem->Write(rsv_pc, 4, word) != mosaic::AccessStatus::kOk) {
    Fail("writing the reserved encoding", name);
  }
  m.StopOnExit();
  m.Reset();
  m.Run();
  m.Drain();
  // The illegal-instruction exception, precise: one entry, at the reserved
  // encoding's own PC, with its own bits as the trap value.
  m.Check(std::string(name) + " takes exactly one illegal-instruction exception",
          m.traps().size() == 1 && m.traps().front().cause == kCauseIllegalInsn,
          "traps=" + Dec(m.traps().size()) + " cause=" +
              (m.traps().empty() ? Dec(0) : Dec(m.traps().front().cause)) +
              " expected 2 -- " + m.Diagnose());
  if (m.traps().size() == 1) {
    const TrapRec& t = m.traps().front();
    m.Check(std::string(name) + " traps at its own PC",
            t.epc == rsv_pc,
            "epc=" + U64(t.epc) + " expected " + U64(rsv_pc));
    m.Check(std::string(name) + " reports its own encoding bits in mtval",
            t.tval == word && dut->o_csr_mtval_o == word,
            "tval=" + U64(t.tval) + " mtval=" + U64(dut->o_csr_mtval_o) +
                " expected " + U64(word));
    m.Check(std::string(name) + " entered the handler the program installed",
            t.target == g.reset_vector + kHandlerOffset,
            "target=" + U64(t.target) + " expected " +
                U64(g.reset_vector + kHandlerOffset));
  }
  m.Check(std::string(name) + " itself retires nothing",
          m.retired() == preamble,
          "retired=" + Dec(m.retired()) + " expected only the " + Dec(preamble) +
              " preamble instruction(s)");
  m.Check(std::string(name) +
              ": the handler recovered and the program reached its exit protocol",
          mem->finished() && mem->passed() && mem->exit_code() == 1,
          "finished=" + Dec(mem->finished() ? 1 : 0) +
              " exit=" + U64(mem->exit_code()));
  m.Check(std::string(name) + ": the CSR file holds the illegal-instruction entry",
          dut->o_csr_mcause_o == kCauseIllegalInsn &&
              dut->o_csr_mtvec_o == g.reset_vector + kHandlerOffset,
          "mcause=" + U64(dut->o_csr_mcause_o) + " mtvec=" +
              U64(dut->o_csr_mtvec_o));
  m.Check(std::string(name) + " leaves the ROB empty", dut->o_rob_occupied_o == 0,
          "occupied=" + Dec(dut->o_rob_occupied_o));
  m.Check(std::string(name) + " is parked in the exit protocol's WFI",
          dut->o_wfi_halt_o != 0, "o_wfi_halt=0 -- " + m.Diagnose());
}

// An address a CBO must fault on: the operation is a store-class access, so the
// refusal is a store access fault (cause 7) with the effective address in tval
// and the CBO's own PC in epc (cmo.adoc norm:fault_excep_csr).
void ScenarioAddressFault(Vmosaic_core_tb* dut, mosaic::ClockDriver* clk,
                          mosaic::Reporter* rep, const Geometry& g,
                          mosaic::MemoryModel* mem, uint32_t word,
                          uint64_t addr, const char* name) {
  Machine m(dut, clk, rep, g, mem, 4000);
  m.SetPhase(std::string("address fault: ") + name);
  m.StopOnTrap();
  Prog p;
  EmitInstallVector(p, g.reset_vector);
  EmitConst64(p, 9, 10, addr, "x9 = the faulting address");
  const size_t cbo_index = p.Size();
  p.Emit(word, name, -1, 0, true);
  m.LoadProgram(p);
  m.StopOnTrap();
  m.Reset();
  m.Run();
  m.Check(std::string(name) + " raises exactly one trap", m.traps().size() == 1,
          "traps=" + Dec(m.traps().size()) + " -- " + m.Diagnose());
  if (m.traps().empty()) return;
  const TrapRec& t = m.traps().front();
  m.Check(std::string(name) + " is a STORE access fault (cause 7)",
          t.cause == kCauseStoreAccessFault,
          "cause=" + Dec(t.cause) + " expected 7");
  m.Check(std::string(name) + " reports the effective address in tval",
          t.tval == addr,
          "tval=" + U64(t.tval) + " expected " + U64(addr));
  m.Check(std::string(name) + " names the CBO instruction in mepc",
          t.epc == g.reset_vector + 4ull * cbo_index,
          "mepc=" + U64(t.epc) + " expected " +
              U64(g.reset_vector + 4ull * cbo_index));
  m.Check(std::string(name) + " is not an illegal instruction",
          dut->o_illegal_o == 0,
          "illegal=" + Dec(dut->o_illegal_o));
  m.Check(std::string(name) + " retires nothing before it",
          m.retired() == cbo_index,
          "retired=" + Dec(m.retired()) + " expected " + Dec(cbo_index));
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

  if (options.case_id != "core.cbo_program") {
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
    Geometry g;
    g.xlen = dut.o_geom_xlen_o;
    g.retire_width = dut.o_geom_retire_width_o;
    g.rob_entries = dut.o_geom_rob_entries_o;
    g.prf_entries = dut.o_geom_prf_entries_o;
    g.seq_w = dut.o_geom_seq_w_o;
    g.reset_vector = dut.o_geom_reset_vector_o;
    if (g.reset_vector == 0 || g.retire_width == 0) {
      Fail("geometry", "the DUT published no reset vector");
    }

    // The architectural behaviour, one scenario at a time. Each scenario resets
    // the machine and runs its own program, so a failure names the operation it
    // is about.
    ScenarioClean(&dut, &clk, &reporter, g, &memory);
    ScenarioFlush(&dut, &clk, &reporter, g, &memory);
    ScenarioInval(&dut, &clk, &reporter, g, &memory);
    ScenarioZeroAbsent(&dut, &clk, &reporter, g, &memory);
    ScenarioZeroResident(&dut, &clk, &reporter, g, &memory);
    ScenarioPageBoundary(&dut, &clk, &reporter, g, &memory);
    ScenarioDeviceNoFault(&dut, &clk, &reporter, g, &memory);
    ScenarioPrefetch(&dut, &clk, &reporter, g, &memory);
    ScenarioPointerMasking(&dut, &clk, &reporter, g, &memory);

    // The illegal direction: reserved CBO encodings, in both of the fields the
    // encoding reserves.
    ScenarioReserved(&dut, &clk, &reporter, g, &memory,
                     EncCbo(3, 9), "cbo rs2=00011 (reserved)");
    ScenarioReserved(&dut, &clk, &reporter, g, &memory,
                     EncCbo(5, 9), "cbo rs2=00101 (reserved)");
    ScenarioReserved(&dut, &clk, &reporter, g, &memory,
                     EncCboUpper(1, kCboInval, 9), "cbo imm[11:5]=1 (reserved)");
    ScenarioReserved(&dut, &clk, &reporter, g, &memory,
                     EncCbo(kCboInval, 9) | (1u << 7), "cbo rd=1 (reserved)");

    // An address a CBO must fault on, and the address of one that must not.
    ScenarioAddressFault(&dut, &clk, &reporter, g, &memory,
                         EncCbo(kCboInval, 9), kNoRegion,
                         "cbo.inval to an address in no region");
    ScenarioAddressFault(&dut, &clk, &reporter, g, &memory,
                         EncCbo(kCboZero, 9), kRomBase,
                         "cbo.zero to the read-only boot ROM");
    ScenarioAddressFault(&dut, &clk, &reporter, g, &memory,
                         EncCbo(kCboFlush, 9), kUnmapped,
                         "cbo.flush to an unmapped address");

    detail = "all CBO scenarios exercised";
  } catch (const Failure& f) {
    reporter.Mismatch(f.what, "the I-093 cache-block group executes through the core",
                      "the machine stalled or produced the wrong effect");
    passed = false;
    detail = "contract violated: " + f.what;
  }

  dut.final();
  reporter.Check(passed, "no contract violation");
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
