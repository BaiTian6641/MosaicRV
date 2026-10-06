// ============================================================================
// tb_core_svinval.cpp -- CASE=core.svinval_program, work package I-092 (the
// M44 clause: the Svinval extension).
//
// ---------------------------------------------------------------- the source
//
// Every claim below comes from the *ratified* text, not from a mnemonic table:
//
//   * riscv-isa-manual, `src/priv/svinval.adoc`, the chapter "Extension for
//     Fine-Grained Address-Translation Cache Invalidation", and its wavedrom
//     blocks for sinval.vma / sfence.w.inval / sfence.inval.ir;
//   * cross-checked against riscv/riscv-opcodes, `extensions/rv_svinval`.
//
// The encodings (opcode 1110011, funct3 000, rd = 00000):
//
//   SINVAL.VMA       funct7 0001011, rs1 = the address, rs2 = the ASID;
//   SFENCE.W.INVAL   funct7 0001100, rs1 = 00000, rs2 = 00000;
//   SFENCE.INVAL.IR  funct7 0001100, rs1 = 00000, rs2 = 00001.
//
// Everything else on those funct7s is reserved and must stay an illegal
// instruction. The driver *builds* those reserved words from the fields rather
// than trusting a mnemonic, so a reserved encoding is a number here.
//
// ------------------------------------------------------------- the semantics
//
//   * "The SINVAL.VMA instruction invalidates any address-translation cache
//     entries that an SFENCE.VMA instruction with the same values of rs1 and
//     rs2 would invalidate"
//     (norm:Svinval_sinval_vma_invalidates_same_as_sfence_vma). The case checks
//     that on the *integrated* core: a page is translated, its PTE is patched,
//     a SINVAL.VMA is executed, and the next load must observe the new mapping
//     -- the exact program `tlb.sfence_vma` runs for the SFENCE.VMA instruction
//     half, which is the same effect the extension promises.
//   * both caches: the same instruction must drop the data TLB's entry *and*
//     the instruction TLB's entry, because `SINVAL.VMA` drives the one
//     invalidate wire both `mosaic_tlb` instances listen to. The I-TLB half is
//     observed through the instruction TLB's own counters (exposed for this
//     case) and through the physical PTE reads a re-fetch of the invalidated
//     page must issue -- "a hit is the absence of a PTE read", the same proof
//     `tlb.sfence_vma` uses.
//   * legality: "SINVAL.VMA ... require[s] the same permissions and raise[s] the
//     same exceptions as SFENCE.VMA ... an attempt to execute any of these
//     instructions in U-mode always raises an illegal-instruction exception",
//     and "an attempt to execute SINVAL.VMA ... in S-mode ... when mstatus.TVM=1
//     also raises an illegal-instruction exception" (norm:Svinval_illegal_
//     instruction_u_mode / norm:Svinval_illegal_instruction_tvm).
//   * the two ordering instructions: "SFENCE.W.INVAL and SFENCE.INVAL.IR are
//     unaffected by the mstatus.TVM and hstatus.VTVM fields and hence are
//     always permitted in S-mode" (norm:Svinval_sfence_w_inval_inval_s_vs_mode),
//     but attempting either in U-mode raises an illegal instruction
//     (norm:Svinval_sfence_w_inval_inval_u_mode).
//
// ------------------------------------------------------------------ ordering
//
// The extension says a SINVAL.VMA "is only ordered with respect to SFENCE.VMA,
// SFENCE.W.INVAL, and SFENCE.INVAL.IR instructions", and the NOTE blesses the
// simple implementation: "simpler implementations may implement SINVAL.VMA ...
// identically to SFENCE.VMA ..., while implementing SFENCE.W.INVAL and
// SFENCE.INVAL.IR instructions as no-ops."
//
// This machine takes that option, and the guarantee it makes is stronger than
// the extension requires: **outside** an SFENCE.W.INVAL ... SFENCE.INVAL.IR
// window a SINVAL.VMA performs its invalidation at its own point in program
// order, exactly as an SFENCE.VMA with the same rs1/rs2 would, and is never
// skipped or reordered; **inside** the window the extension *permits* skipping
// or reordering but does not require it, so performing each invalidation is
// conforming. The case controls both directions: the bracketed sequence must
// have an SFENCE.VMA's effect (norm:Svinval_sequence_rs1_rs2), and a *bare*
// SINVAL.VMA outside any window must still invalidate (the mandatory direction).
//
// ------------------------------------------------------------- what is expected
//
// Nothing is read back out of the DUT for the *expectations*: each check is a
// hand-written rule quoted above, and the observables are the architectural
// ones -- the values the program loads, the trap port (cause and mepc), and the
// two TLBs' own counters plus the PTE reads the walkers issue on the data port.
//
// ------------------------------------------------------------- the controls
//
// tools/run_svinval_controls.py rebuilds this case from a deleted build
// directory with one defect injected at a time and requires each to fail here
// by name:
//
//   MOSAIC_CORE_MUTANT_SVINVAL_U_LEGAL        a U-mode form executes
//   MOSAIC_CORE_MUTANT_SVINVAL_NOOP           SINVAL.VMA invalidates nothing
//   MOSAIC_CORE_MUTANT_SVINVAL_WINDOW_ONLY    a SINVAL.VMA outside the window is
//                                             skipped (the ordering break)
//   MOSAIC_CORE_MUTANT_SVINVAL_RESERVED_LEGAL a reserved encoding executes
//
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <map>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#include "Vmosaic_core_tb.h"
#include "memory_model.h"
#include "mosaic_platform.h"
#include "sim_common.h"

using mosaic::AccessStatus;
using mosaic::MemoryModel;

namespace {

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

std::string U64(uint64_t v) { return mosaic::Hex(v); }
std::string Dec(uint64_t v) { return std::to_string(v); }
bool Debug() { return std::getenv("SVINVAL_DEBUG") != nullptr; }

// The ISA's exception code for an illegal instruction.
constexpr uint32_t kExcIllegal = 2;

// ------------------------------------------------------------------ encodings
uint32_t EncI(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return ((static_cast<uint32_t>(imm) & 0xFFFu) << 20) | (rs1 << 15) | (f3 << 12) |
         (rd << 7) | op;
}
uint32_t EncS(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) {
  const uint32_t u = static_cast<uint32_t>(imm);
  return (((u >> 5) & 0x7Fu) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) |
         ((u & 0x1Fu) << 7) | op;
}
uint32_t Lui(uint32_t rd, uint32_t imm20) { return (imm20 << 12) | (rd << 7) | 0x37u; }
uint32_t Addi(uint32_t rd, uint32_t rs1, int32_t imm) { return EncI(imm, rs1, 0, rd, 0x13u); }
uint32_t Slli(uint32_t rd, uint32_t rs1, uint32_t sh) { return EncI(static_cast<int32_t>(sh), rs1, 1, rd, 0x13u); }
uint32_t Srli(uint32_t rd, uint32_t rs1, uint32_t sh) { return EncI(static_cast<int32_t>(sh), rs1, 5, rd, 0x13u); }
uint32_t Or(uint32_t rd, uint32_t rs1, uint32_t rs2) {
  return (rs2 << 20) | (rs1 << 15) | (rd << 7) | (6u << 12) | 0x33u;
}
uint32_t Ld(uint32_t rd, uint32_t rs1, int32_t imm) { return EncI(imm, rs1, 3, rd, 0x03u); }
uint32_t Sd(uint32_t rs2, uint32_t rs1, int32_t imm) { return EncS(imm, rs2, rs1, 3, 0x23u); }
uint32_t Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) { return EncI(static_cast<int32_t>(csr), rs1, 1, rd, 0x73u); }
uint32_t Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1) { return EncI(static_cast<int32_t>(csr), rs1, 2, rd, 0x73u); }
uint32_t Mret() { return EncI(0x302, 0, 0, 0, 0x73u); }
uint32_t Jal(uint32_t rd, int32_t off) {
  const uint32_t u = static_cast<uint32_t>(off);
  return (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) |
         (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xFFu) << 12) | (rd << 7) | 0x6Fu;
}
uint32_t Jalr(uint32_t rd, uint32_t rs1, int32_t imm) { return EncI(imm, rs1, 0, rd, 0x67u); }

// The three Svinval instructions, from their funct7/rs1/rs2 fields.
uint32_t SinvalVma(uint32_t rs1, uint32_t rs2) {
  return EncI(static_cast<int32_t>(0x160u | (rs2 & 0x1Fu)), rs1, 0, 0, 0x73u);
}
uint32_t SfenceWInval() { return EncI(0x180, 0, 0, 0, 0x73u); }
uint32_t SfenceInvalIr() { return EncI(0x181, 0, 0, 0, 0x73u); }

constexpr uint32_t kCsrMstatus = 0x300, kCsrMtvec = 0x305, kCsrMepc = 0x341;
constexpr uint32_t kCsrPmpcfg0 = 0x3A0, kCsrPmpaddr0 = 0x3B0, kCsrSatp = 0x180;

// ------------------------------------------------------------- physical layout
constexpr uint64_t kRamBase = MOSAIC_RAM_BASE;
constexpr uint64_t kProgM   = kRamBase;             // reset vector
constexpr uint64_t kSpinHandler = kRamBase + 0x200; // `jal x0, 0`
constexpr uint64_t kSkipHandler = kRamBase + 0x280; // skips mepc += 4
constexpr uint64_t kProgS   = kRamBase + 0x400;
constexpr uint64_t kProgU   = kRamBase + 0x800;
constexpr uint64_t kDone0   = kRamBase + 0xC00;
constexpr uint64_t kDone1   = kRamBase + 0xC08;
constexpr uint64_t kDone    = kRamBase + 0xC10;

constexpr uint64_t kRoot = kRamBase + 0x10000;
constexpr uint64_t kL1   = kRamBase + 0x11000;
constexpr uint64_t kL0   = kRamBase + 0x12000;
constexpr uint64_t kPageA = kRamBase + 0x20000;   // data page for kVx
constexpr uint64_t kPageB = kRamBase + 0x21000;   // the second mapping of kVx
constexpr uint64_t kPageC = kRamBase + 0x22000;   // code page for kVxC
constexpr uint64_t kDataA = 0x1111AAAAull;
constexpr uint64_t kDataB = 0x2222BBBBull;

// kVx and kVxC are two leaves of the same page-table tree (vpn2=1, vpn1=1),
// distinct only in vpn0, so a by-address invalidation of one leaves the other.
constexpr uint64_t kVx  = (1ull << 30) | (1ull << 21) | (0x20ull << 12);
constexpr uint64_t kVxC = (1ull << 30) | (1ull << 21) | (0x21ull << 12);

constexpr uint64_t kVxPteAddr  = kL0 + 8ull * 0x20;
constexpr uint64_t kVxCPteAddr = kL0 + 8ull * 0x21;

uint64_t Pp(uint64_t page_addr) { return page_addr >> 12; }

uint64_t Pte(uint64_t ppn, bool v, bool r, bool w, bool x, bool u, bool g, bool a,
             bool d) {
  uint64_t p = (ppn & ((UINT64_C(1) << 44) - 1)) << 10;
  if (d) p |= 1ull << 7;
  if (a) p |= 1ull << 6;
  if (g) p |= 1ull << 5;
  if (u) p |= 1ull << 4;
  if (x) p |= 1ull << 3;
  if (w) p |= 1ull << 2;
  if (r) p |= 1ull << 1;
  if (v) p |= 1ull << 0;
  return p;
}
uint64_t PteNonleaf(uint64_t next) { return Pte(Pp(next), true, false, false, false, false, false, false, false); }

bool MemRead8(MemoryModel* mem, uint64_t addr, uint64_t* out) {
  uint64_t value = 0;
  for (unsigned i = 0; i < 8; i++) {
    uint64_t byte = 0;
    if (mem->Read(addr + i, 1, &byte) != AccessStatus::kOk) return false;
    value |= (byte & 0xffull) << (8 * i);
  }
  *out = value;
  return true;
}
bool MemWrite8(MemoryModel* mem, uint64_t addr, uint64_t value) {
  for (unsigned i = 0; i < 8; i++) {
    if (mem->Write(addr + i, 1, (value >> (8 * i)) & 0xffull) != AccessStatus::kOk) return false;
  }
  return true;
}

// ------------------------------------------------------------- program emitter
struct Emitter {
  std::map<uint64_t, uint32_t>* img;
  uint64_t pc;
  void W(uint32_t word) { (*img)[pc] = word; pc += 4; }
  // A 4-instruction constant load; every address this case materialises fits in
  // 32 bits, so the placeholder and the real load are always the same length.
  void Li32(uint32_t rd, uint32_t v) {
    const uint32_t hi = (v + 0x800u) >> 12;
    const int32_t lo = static_cast<int32_t>(v & 0xFFFu) - ((v & 0x800u) ? 0x1000 : 0);
    W(Lui(rd, hi & 0xFFFFFu));
    W(Addi(rd, rd, lo));
    W(Slli(rd, rd, 32));
    W(Srli(rd, rd, 32));
  }
  uint64_t PlaceholderLi32(uint32_t rd) {
    const uint64_t at = pc;
    Li32(rd, 0);
    return at;
  }
  void Li(uint32_t rd, uint64_t value) {
    if (value <= 0xFFFFFFFFull) {
      Li32(rd, static_cast<uint32_t>(value));
      return;
    }
    Li32(rd, static_cast<uint32_t>(value >> 32));
    W(Slli(rd, rd, 32));
    Li32(31u, static_cast<uint32_t>(value & 0xFFFFFFFFull));
    W(Or(rd, rd, 31u));
  }
};
void SetLi32(std::map<uint64_t, uint32_t>* img, uint64_t at, uint32_t rd, uint32_t v) {
  Emitter e{img, at};
  e.Li32(rd, v);
}

// ------------------------------------------------------------- the core harness
struct CoreObs {
  uint64_t trap_count = 0;
  // (cause, epc, tval) per entry, as the trap port published them.
  std::vector<std::array<uint64_t, 3>> traps;
};

class CoreHarness {
 public:
  CoreHarness(Vmosaic_core_tb* dut, MemoryModel* mem, std::map<uint64_t, uint32_t>* img)
      : dut_(dut), mem_(mem), img_(img) {}

  const CoreObs& obs() const { return obs_; }
  const std::vector<std::array<uint64_t, 3>>& data_txns() const { return data_txns_; }
  uint64_t cycles() const { return cycles_; }

  void Reset(int n) { for (int i = 0; i < n; i++) Cycle(true); }

  void Cycle(bool rst) {
    if (cycles_ >= 200000) Fail("harness", "the run did not finish");
    dut_->rst = rst ? 1 : 0;
    dut_->irq_soft_i = 0;
    dut_->irq_timer_i = 0;
    dut_->irq_ext_i = 0;
    dut_->mtime_i = mtime_++;
    dut_->imem_req_ready_i = 1;
    dut_->imem_rsp_valid_i = !imem_ready_.empty() ? 1 : 0;
    if (!imem_ready_.empty()) {
      dut_->imem_rsp_rdata_i = imem_ready_.front().word;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = imem_ready_.front().id;
      dut_->imem_rsp_epoch_i = imem_ready_.front().epoch;
      dut_->imem_rsp_len_i = 4;
    } else {
      dut_->imem_rsp_rdata_i = 0; dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = 0; dut_->imem_rsp_epoch_i = 0; dut_->imem_rsp_len_i = 0;
    }
    dut_->dmem_req_ready_i = 1;
    dut_->dmem_rsp_valid_i = !dmem_ready_.empty() ? 1 : 0;
    if (!dmem_ready_.empty()) {
      dut_->dmem_rsp_rdata_i = dmem_ready_.front().rdata;
      dut_->dmem_rsp_fault_i = dmem_ready_.front().fault ? 1 : 0;
    } else {
      dut_->dmem_rsp_rdata_i = 0; dut_->dmem_rsp_fault_i = 0;
    }
    dut_->ext_write_valid_i = 0; dut_->ext_write_addr_i = 0; dut_->ext_write_bytes_i = 0;
    for (uint32_t c = 0; c < dut_->o_geom_clusters_o; c++) {
      dut_->arb_req_valid_i[c] = 0;
    }
    dut_->arb_head_valid_i = 0; dut_->arb_head_retire_i = 0;
    // Park the standalone PTW and TLB the wrapper instantiates beside the core.
    dut_->ptw_xl_valid_i = 0; dut_->ptw_xl_va_i = 0; dut_->ptw_xl_kind_i = 0;
    dut_->ptw_xl_priv_i = 0; dut_->ptw_xl_mode_i = 0; dut_->ptw_xl_ppn_i = 0;
    dut_->ptw_xl_sum_i = 0; dut_->ptw_xl_mxr_i = 0; dut_->ptw_xl_cancel_i = 0;
    dut_->ptw_xl_rsp_ready_i = 1; dut_->ptw_mem_req_ready_i = 1;
    dut_->ptw_mem_rsp_valid_i = 0; dut_->ptw_mem_rsp_rdata_i = 0; dut_->ptw_mem_rsp_fault_i = 0;
    dut_->tlb_xl_valid_i = 0; dut_->tlb_xl_va_i = 0; dut_->tlb_xl_kind_i = 0;
    dut_->tlb_xl_priv_i = 0; dut_->tlb_xl_mode_i = 0; dut_->tlb_xl_ppn_i = 0;
    dut_->tlb_xl_asid_i = 0; dut_->tlb_xl_sum_i = 0; dut_->tlb_xl_mxr_i = 0;
    dut_->tlb_xl_cancel_i = 0; dut_->tlb_xl_rsp_ready_i = 1;
    dut_->tlb_sfence_valid_i = 0; dut_->tlb_sfence_va_i = 0;
    dut_->tlb_sfence_has_va_i = 0; dut_->tlb_sfence_asid_i = 0;
    dut_->tlb_sfence_has_asid_i = 0; dut_->tlb_satp_write_i = 0;
    dut_->tlb_mem_req_ready_i = 1; dut_->tlb_mem_rsp_valid_i = 0;
    dut_->tlb_mem_rsp_rdata_i = 0; dut_->tlb_mem_rsp_fault_i = 0;

    dut_->clk = 0;
    dut_->eval();

    if (dut_->o_trap_valid_o != 0 && !rst) {
      obs_.traps.push_back(
          {dut_->o_trap_cause_o, dut_->o_trap_epc_o, dut_->o_trap_tval_o});
      obs_.trap_count++;
    }
    const bool dmem_accept = bus_reset_.MayAccept(rst, (dut_->dmem_req_valid_o != 0) &&
                                                       (dut_->dmem_req_ready_i != 0));
    const bool dmem_pop = bus_reset_.MayDeliver(rst) && (dut_->dmem_rsp_valid_i != 0) &&
                          (dut_->dmem_rsp_ready_o != 0);
    const bool imem_accept = bus_reset_.MayAccept(rst, (dut_->imem_req_valid_o != 0) &&
                                                       (dut_->imem_req_ready_i != 0));
    const bool imem_pop = bus_reset_.MayDeliver(rst) && (dut_->imem_rsp_valid_i != 0) &&
                          (dut_->imem_rsp_ready_o != 0);
    const uint64_t dmem_addr = dut_->dmem_req_addr_o;
    const uint64_t dmem_wdata = dut_->dmem_req_wdata_o;
    const bool dmem_we = dut_->dmem_req_we_o != 0;
    const uint64_t imem_addr = dut_->imem_req_addr_o;
    const uint64_t imem_id = dut_->imem_req_id_o;
    const uint64_t imem_epoch = dut_->imem_req_epoch_o;

    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();
    ++cycles_;

    if (imem_pop) imem_ready_.pop_front();
    if (dmem_pop) dmem_ready_.pop_front();
    if (imem_accept) {
      auto it = img_->find(imem_addr);
      ImemRsp r;
      r.word = (it == img_->end()) ? 0x0000006Fu : it->second;
      r.id = imem_id;
      r.epoch = imem_epoch;
      imem_ready_.push_back(r);
    }
    if (dmem_accept) {
      data_txns_.push_back({dmem_addr, dmem_we ? 1ull : 0ull, dmem_wdata});
      Rsp r;
      if (dmem_we) {
        r.fault = !MemWrite8(mem_, dmem_addr, dmem_wdata);
        r.rdata = 0;
      } else {
        r.fault = !MemRead8(mem_, dmem_addr, &r.rdata);
        if (r.fault) r.rdata = 0;
      }
      dmem_ready_.push_back(r);
    }
  }

 private:
  struct Rsp { uint64_t rdata = 0; bool fault = false; };
  struct ImemRsp { uint32_t word = 0; uint64_t id = 0; uint64_t epoch = 0; };
  Vmosaic_core_tb* dut_;
  mosaic::BusResetGate bus_reset_;
  MemoryModel* mem_;
  std::map<uint64_t, uint32_t>* img_;
  uint64_t cycles_ = 0;
  uint64_t mtime_ = 0;
  std::deque<ImemRsp> imem_ready_;
  std::deque<Rsp> dmem_ready_;
  std::vector<std::array<uint64_t, 3>> data_txns_;
  CoreObs obs_;
};

// A run: the memory model, the instruction image, and the harness over them.
struct Run {
  MemoryModel mem;
  std::map<uint64_t, uint32_t> img;
  CoreHarness* harness = nullptr;

  ~Run() { delete harness; }
};

// Runs until `word` at `marker` is non-zero, or fails after `limit` cycles.
void RunToMarker(Vmosaic_core_tb* dut, Run* run, uint64_t marker, uint64_t limit,
                 const std::string& where) {
  run->harness = new CoreHarness(dut, &run->mem, &run->img);
  run->harness->Reset(4);
  for (uint64_t i = 0; i < limit; i++) {
    run->harness->Cycle(false);
    uint64_t v = 0;
    if (MemRead8(&run->mem, marker, &v) && v != 0) return;
  }
  Fail(where, "the program did not reach its completion marker");
}

// Runs a fixed number of cycles (a run whose whole point is the trap it takes).
void RunCycles(Vmosaic_core_tb* dut, Run* run, uint64_t cycles) {
  run->harness = new CoreHarness(dut, &run->mem, &run->img);
  run->harness->Reset(4);
  for (uint64_t i = 0; i < cycles; i++) run->harness->Cycle(false);
}

void PutPte(Run* run, uint64_t table, unsigned index, uint64_t value) {
  if (!MemWrite8(&run->mem, table + 8ull * index, value)) {
    Fail("tables", "cannot write the PTE at " + U64(table + 8ull * index));
  }
}
void ZeroTable(Run* run, uint64_t table) {
  for (unsigned i = 0; i < 512; i++) PutPte(run, table, i, 0);
}

// The M-mode preamble every program starts with: a trap vector and a PMP entry
// that lets S and U reach RAM (with no PMP entry, S/U accesses are refused, and
// no S/U-mode instruction could even be fetched).
void EmitMPreamble(Emitter& e, uint64_t handler) {
  e.Li(5, handler);                              e.W(Csrrw(0, kCsrMtvec, 5));
  e.Li(5, 0x0F);                                 e.W(Csrrw(0, kCsrPmpcfg0, 5));
  e.Li(5, (kRamBase + MOSAIC_RAM_SIZE) >> 2);    e.W(Csrrw(0, kCsrPmpaddr0, 5));
}

void EmitSpinHandler(std::map<uint64_t, uint32_t>* img) {
  Emitter e{img, kSpinHandler};
  e.W(Jal(0, 0));
}
// Skips the trapping instruction: mepc += 4 then mret. Clobbers x31 only.
void EmitSkipHandler(std::map<uint64_t, uint32_t>* img) {
  Emitter e{img, kSkipHandler};
  e.W(Csrrs(31, kCsrMepc, 0));
  e.W(Addi(31, 31, 4));
  e.W(Csrrw(0, kCsrMepc, 31));
  e.W(Mret());
}

// ---- 1. the three instructions in M-mode retire and write nothing ----------
void RunNormal(Vmosaic_core_tb* dut, mosaic::Reporter* reporter, uint64_t* comparisons) {
  Run run;
  EmitSpinHandler(&run.img);
  {
    Emitter e{&run.img, kProgM};
    EmitMPreamble(e, kSpinHandler);
    e.W(SfenceWInval());
    e.W(SfenceInvalIr());
    e.W(SinvalVma(0, 0));
    e.Li(5, kDone); e.Li(6, 0x1111); e.W(Sd(6, 5, 0));
    e.W(Jal(0, 0));
  }
  RunToMarker(dut, &run, kDone, 4000, "svinval/normal");
  uint64_t done = 0;
  MemRead8(&run.mem, kDone, &done);
  (*comparisons)++;
  if (run.harness->obs().trap_count != 0) {
    reporter->Mismatch("svinval/normal", "no trap",
                       Dec(run.harness->obs().trap_count) + " (first cause " +
                           Dec(run.harness->obs().traps[0][0]) + ")");
    Fail("svinval/normal", "an instruction of the group trapped in M-mode");
  }
  if (done != 0x1111) {
    reporter->Mismatch("svinval/normal", U64(0x1111), U64(done));
    Fail("svinval/normal", "the three instructions did not retire to completion");
  }
}

// ---- 2/3. a reserved encoding takes the illegal-instruction exception -------
//
// A decoder-reserved encoding is an illegal instruction like any other: one
// precise exception (cause 2) at the reserved word's own PC, the reserved word's
// own bits in mtval, and nothing retired for it. The program installs the skip
// handler, so the machine recovers the way the privileged text gives the
// handler the choice to: mepc is advanced past the reserved word and MRET
// resumes after it, which is how the completion marker gets written. A build
// that legalised the reserved word would execute it as a no-op and reach the
// marker with no exception taken -- the difference the checks below see. The
// no-effect direction is named per encoding: a legalised SINVAL.VMA would have
// pulsed both translation caches, and a legalised window instruction would
// have been an sfence-class no-op that still reached the TLBs.
void RunReserved(Vmosaic_core_tb* dut, mosaic::Reporter* reporter,
                 uint64_t* comparisons, uint32_t word, const std::string& where) {
  Run run;
  EmitSkipHandler(&run.img);
  uint64_t rsv_pc = 0;
  {
    Emitter e{&run.img, kProgM};
    EmitMPreamble(e, kSkipHandler);
    e.Li(1, 0x5A5A);        // a known value in x1, the rd a legalised SINVAL.VMA
                            // encoding would write
    rsv_pc = e.pc;
    e.W(word);
    e.Li(5, kDone); e.Li(6, 0x9999); e.W(Sd(6, 5, 0));
    e.W(Jal(0, 0));
  }
  const uint64_t dtlb_before = dut->o_core_tlb_sfence_ctr_o;
  const uint64_t itlb_before = dut->o_core_itlb_sfence_ctr_o;
  RunToMarker(dut, &run, kDone, 8000, where);
  uint64_t done = 0;
  MemRead8(&run.mem, kDone, &done);
  (*comparisons)++;
  const auto& traps = run.harness->obs().traps;
  if (traps.size() != 1 || traps[0][0] != kExcIllegal || traps[0][1] != rsv_pc) {
    reporter->Mismatch(where,
                       "one illegal-instruction exception at the reserved word",
                       Dec(traps.size()) + " traps" +
                           (traps.empty()
                                ? ""
                                : ", first cause " + Dec(traps[0][0]) + " at " +
                                      U64(traps[0][1])));
    Fail(where, "a reserved encoding did not take the precise illegal-instruction "
                "exception");
  }
  if (traps[0][2] != word || dut->o_csr_mtval_o != word) {
    reporter->Mismatch(where, "the reserved encoding's own bits in mtval",
                       "tval=" + U64(traps[0][2]) + " mtval=" +
                           U64(dut->o_csr_mtval_o) + " expected " + U64(word));
    Fail(where, "the illegal-instruction exception did not name the encoding");
  }
  if (done != 0x9999) {
    reporter->Mismatch(where, "the skip handler recovered and execution continued",
                       U64(done));
    Fail(where, "execution did not continue past the reserved encoding");
  }
  if (dut->o_core_tlb_sfence_ctr_o != dtlb_before ||
      dut->o_core_itlb_sfence_ctr_o != itlb_before) {
    reporter->Mismatch(where, "neither translation cache was pulsed",
                       Dec(dut->o_core_tlb_sfence_ctr_o - dtlb_before) + "/" +
                           Dec(dut->o_core_itlb_sfence_ctr_o - itlb_before) +
                           " pulses");
    Fail(where, "a reserved encoding reached the translation caches");
  }
  if (dut->o_csr_mcause_o != kExcIllegal ||
      dut->o_csr_mepc_o != rsv_pc + 4 ||
      dut->o_csr_mtvec_o != kSkipHandler) {
    reporter->Mismatch(where,
                       "the CSR file holds the illegal-instruction entry and the "
                       "handler's mepc write",
                       "mcause=" + U64(dut->o_csr_mcause_o) + " mepc=" +
                           U64(dut->o_csr_mepc_o) + " mtvec=" +
                           U64(dut->o_csr_mtvec_o));
    Fail(where, "the CSR file does not describe the illegal-instruction recovery");
  }
}

// ---- 4. U-mode refuses all three -------------------------------------------
void RunUMode(Vmosaic_core_tb* dut, mosaic::Reporter* reporter, uint64_t* comparisons) {
  Run run;
  EmitSkipHandler(&run.img);
  uint64_t u0 = 0, u1 = 0, u2 = 0;
  {
    Emitter e{&run.img, kProgU};
    u0 = e.pc; e.W(SinvalVma(0, 0));
    u1 = e.pc; e.W(SfenceWInval());
    u2 = e.pc; e.W(SfenceInvalIr());
    e.Li(5, kDone); e.Li(6, 0x4444); e.W(Sd(6, 5, 0));
    e.W(Jal(0, 0));
  }
  {
    Emitter e{&run.img, kProgM};
    EmitMPreamble(e, kSkipHandler);
    e.Li(5, kProgU);                     e.W(Csrrw(0, kCsrMepc, 5));
    e.W(Csrrw(0, kCsrMstatus, 0));       // MPP = U
    e.W(Mret());
    e.W(Jal(0, 0));
  }
  RunToMarker(dut, &run, kDone, 8000, "svinval/u-mode");
  uint64_t done = 0;
  MemRead8(&run.mem, kDone, &done);
  (*comparisons)++;
  const auto& traps = run.harness->obs().traps;
  if (traps.size() != 3) {
    reporter->Mismatch("svinval/u-mode", "three illegal-instruction traps",
                       Dec(traps.size()));
    Fail("svinval/u-mode", "the U-mode attempts did not each take one trap");
  }
  const uint64_t expected[3] = {u0, u1, u2};
  for (size_t i = 0; i < 3; i++) {
    if (traps[i][0] != kExcIllegal || traps[i][1] != expected[i]) {
      reporter->Mismatch("svinval/u-mode",
                         "illegal instruction at " + U64(expected[i]),
                         "cause " + Dec(traps[i][0]) + " at " + U64(traps[i][1]));
      Fail("svinval/u-mode", "a U-mode Svinval instruction did not raise an illegal instruction");
    }
  }
  if (done != 0x4444) {
    reporter->Mismatch("svinval/u-mode", U64(0x4444), U64(done));
    Fail("svinval/u-mode", "control did not resume after the skipped traps");
  }
}

// ---- 5. TVM refuses SINVAL.VMA in S-mode ------------------------------------
void RunTvmSinval(Vmosaic_core_tb* dut, mosaic::Reporter* reporter, uint64_t* comparisons) {
  Run run;
  EmitSpinHandler(&run.img);
  uint64_t spc = 0;
  {
    Emitter e{&run.img, kProgS};
    spc = e.pc; e.W(SinvalVma(0, 0));
    e.Li(5, kDone); e.Li(6, 0x9999); e.W(Sd(6, 5, 0));
    e.W(Jal(0, 0));
  }
  {
    Emitter e{&run.img, kProgM};
    EmitMPreamble(e, kSpinHandler);
    e.Li(5, kProgS);          e.W(Csrrw(0, kCsrMepc, 5));
    e.Li(5, 0x100800);        e.W(Csrrw(0, kCsrMstatus, 5));   // MPP=S, TVM=1
    e.W(Mret());
    e.W(Jal(0, 0));
  }
  RunCycles(dut, &run, 4000);
  (*comparisons)++;
  const auto& traps = run.harness->obs().traps;
  if (traps.empty() || traps[0][0] != kExcIllegal || traps[0][1] != spc) {
    reporter->Mismatch("svinval/tvm-sinval",
                       "illegal instruction at " + U64(spc),
                       traps.empty() ? "no trap"
                                     : "cause " + Dec(traps[0][0]) + " at " + U64(traps[0][1]));
    Fail("svinval/tvm-sinval", "SINVAL.VMA in S-mode with mstatus.TVM=1 did not trap");
  }
}

// ---- 6. TVM does NOT refuse the two ordering instructions -------------------
void RunTvmOrderingLegal(Vmosaic_core_tb* dut, mosaic::Reporter* reporter, uint64_t* comparisons) {
  Run run;
  EmitSpinHandler(&run.img);
  {
    Emitter e{&run.img, kProgS};
    e.W(SfenceWInval());
    e.W(SfenceInvalIr());
    e.Li(5, kDone); e.Li(6, 0x6666); e.W(Sd(6, 5, 0));
    e.W(Jal(0, 0));
  }
  {
    Emitter e{&run.img, kProgM};
    EmitMPreamble(e, kSpinHandler);
    e.Li(5, kProgS);          e.W(Csrrw(0, kCsrMepc, 5));
    e.Li(5, 0x100800);        e.W(Csrrw(0, kCsrMstatus, 5));   // MPP=S, TVM=1
    e.W(Mret());
    e.W(Jal(0, 0));
  }
  RunToMarker(dut, &run, kDone, 4000, "svinval/tvm-ordering-legal");
  uint64_t done = 0;
  MemRead8(&run.mem, kDone, &done);
  (*comparisons)++;
  if (run.harness->obs().trap_count != 0) {
    reporter->Mismatch("svinval/tvm-ordering-legal", "no trap",
                       Dec(run.harness->obs().trap_count));
    Fail("svinval/tvm-ordering-legal",
         "SFENCE.W.INVAL/SFENCE.INVAL.IR trapped in S-mode with mstatus.TVM=1");
  }
  if (done != 0x6666) {
    reporter->Mismatch("svinval/tvm-ordering-legal", U64(0x6666), U64(done));
    Fail("svinval/tvm-ordering-legal", "the two ordering instructions did not retire");
  }
}

// ---- 7. invalidation: the window's effect, and the mandatory bare form ------
void BuildTables(Run* run) {
  ZeroTable(run, kRoot);
  ZeroTable(run, kL1);
  ZeroTable(run, kL0);
  // A 2 MiB identity leaf over RAM: the S-mode code, its data and the page
  // tables are all reachable as VA == PA, so the stub can patch a PTE itself.
  PutPte(run, kRoot, 2, Pte(Pp(kRamBase), true, true, true, true, false, false, true, true));
  PutPte(run, kRoot, 1, PteNonleaf(kL1));
  PutPte(run, kL1, 1, PteNonleaf(kL0));
  PutPte(run, kL0, 0x20, Pte(Pp(kPageA), true, true, true, false, false, false, true, true));
  PutPte(run, kL0, 0x21, Pte(Pp(kPageC), true, false, false, true, false, false, true, true));
}

void EmitSatpSetup(Emitter& e) {
  e.Li(5, (8ull << 60) | (1ull << 44) | Pp(kRoot)); e.W(Csrrw(0, kCsrSatp, 5));
  e.Li(5, kProgS);                                  e.W(Csrrw(0, kCsrMepc, 5));
  e.Li(5, 0x800);                                   e.W(Csrrw(0, kCsrMstatus, 5));
  e.W(Mret());
  e.W(Jal(0, 0));
}

void RunInvalidate(Vmosaic_core_tb* dut, mosaic::Reporter* reporter, uint64_t* comparisons) {
  Run run;
  EmitSpinHandler(&run.img);
  BuildTables(&run);
  MemWrite8(&run.mem, kPageA, kDataA);
  MemWrite8(&run.mem, kPageB, kDataB);
  {
    Emitter e{&run.img, kProgM};
    EmitMPreamble(e, kSpinHandler);
    EmitSatpSetup(e);
  }
  {
    Emitter e{&run.img, kProgS};
    e.Li(6, kVx);
    e.W(Ld(7, 6, 0));                    // install kVx -> kPageA (a walk)
    // ---- inside the window: SFENCE.W.INVAL; SINVAL.VMA; SFENCE.INVAL.IR
    e.W(SfenceWInval());
    e.W(SinvalVma(0, 0));
    e.W(SfenceInvalIr());
    // Patch kVx to kPageB; the w indow's invalidation must make the next load
    // observe it, exactly as one SFENCE.VMA would.
    e.Li(10, Pte(Pp(kPageB), true, true, true, false, false, false, true, true));
    e.Li(11, kVxPteAddr);
    e.W(Sd(10, 11, 0));
    e.W(Ld(12, 6, 0));
    e.Li(13, kDone0); e.W(Sd(12, 13, 0));
    // ---- outside any window: a bare SINVAL.VMA must still invalidate.
    e.Li(10, Pte(Pp(kPageA), true, true, true, false, false, false, true, true));
    e.Li(11, kVxPteAddr);
    e.W(Sd(10, 11, 0));
    e.W(Ld(14, 6, 0));                   // a hit on the kPageB entry installed above
    e.W(SinvalVma(0, 0));                // BARE -- not bracketed by the window
    e.W(Ld(15, 6, 0));
    e.Li(13, kDone1); e.W(Sd(15, 13, 0));
    e.W(Jal(0, 0));
  }
  RunToMarker(dut, &run, kDone1, 30000, "svinval/window-equivalence");
  uint64_t d0 = 0, d1 = 0;
  MemRead8(&run.mem, kDone0, &d0);
  MemRead8(&run.mem, kDone1, &d1);
  if (run.harness->obs().trap_count != 0) {
    reporter->Mismatch("svinval/window-equivalence", "no trap",
                       Dec(run.harness->obs().trap_count));
    Fail("svinval/window-equivalence", "the S-mode invalidation program trapped");
  }
  (*comparisons)++;
  if (d0 != kDataB) {
    reporter->Mismatch("svinval/window-equivalence", U64(kDataB), U64(d0));
    Fail("svinval/window-equivalence",
         "the bracketed SFENCE.W.INVAL/SINVAL.VMA/SFENCE.INVAL.IR sequence did not "
         "have an SFENCE.VMA's effect");
  }
  (*comparisons)++;
  if (d1 != kDataA) {
    reporter->Mismatch("svinval/outside-window-order", U64(kDataA), U64(d1));
    Fail("svinval/outside-window-order",
         "a SINVAL.VMA outside the window did not invalidate (the ordering the "
         "extension requires was broken)");
  }
  // Both caches were pulsed: one wire feeds the data TLB and the instruction TLB.
  (*comparisons)++;
  if (dut->o_core_tlb_sfence_ctr_o < 2 || dut->o_core_itlb_sfence_ctr_o < 2) {
    reporter->Mismatch("svinval/both-tlb-pulsed",
                       "the data and instruction TLBs each pulsed twice",
                       Dec(dut->o_core_tlb_sfence_ctr_o) + "/" +
                           Dec(dut->o_core_itlb_sfence_ctr_o));
    Fail("svinval/both-tlb-pulsed", "a SINVAL.VMA did not reach both translation caches");
  }
}

// ---- 8. the instruction TLB is invalidated too ------------------------------
bool IsVxcWalkAddr(uint64_t addr) {
  return addr == kRoot + 8ull || addr == kL1 + 8ull || addr == kVxCPteAddr;
}

void RunItlb(Vmosaic_core_tb* dut, mosaic::Reporter* reporter, uint64_t* comparisons) {
  Run run;
  EmitSpinHandler(&run.img);
  BuildTables(&run);
  MemWrite8(&run.mem, kPageA, kDataA);
  run.img[kPageC] = Jalr(0, 5, 0);   // the code page returns to the VA in x5
  {
    Emitter e{&run.img, kProgM};
    EmitMPreamble(e, kSpinHandler);
    EmitSatpSetup(e);
  }
  {
    Emitter e{&run.img, kProgS};
    // Fetch the code page once (an I-TLB walk and install), then again (a hit).
    uint64_t p1 = e.PlaceholderLi32(5);
    e.Li(6, kVxC);
    e.W(Jalr(0, 6, 0));
    SetLi32(&run.img, p1, 5, e.pc);
    uint64_t p2 = e.PlaceholderLi32(5);
    e.Li(6, kVxC);
    e.W(Jalr(0, 6, 0));
    SetLi32(&run.img, p2, 5, e.pc);
    // A bare by-address SINVAL.VMA for the code page: outside any window, it must
    // invalidate the instruction TLB's entry for it.
    e.Li(6, kVxC);
    e.W(SinvalVma(6, 0));
    uint64_t p3 = e.PlaceholderLi32(5);
    e.Li(6, kVxC);
    e.W(Jalr(0, 6, 0));
    SetLi32(&run.img, p3, 5, e.pc);
    e.Li(5, kDone); e.Li(6, 0x8888); e.W(Sd(6, 5, 0));
    e.W(Jal(0, 0));
  }
  RunToMarker(dut, &run, kDone, 30000, "svinval/itlb-invalidate");
  uint64_t done = 0;
  MemRead8(&run.mem, kDone, &done);
  if (run.harness->obs().trap_count != 0) {
    reporter->Mismatch("svinval/itlb-invalidate", "no trap",
                       Dec(run.harness->obs().trap_count));
    Fail("svinval/itlb-invalidate", "the instruction-TLB program trapped");
  }
  (*comparisons)++;
  if (done != 0x8888) {
    reporter->Mismatch("svinval/itlb-invalidate", U64(0x8888), U64(done));
    Fail("svinval/itlb-invalidate", "the program did not run to completion");
  }
  // The one SINVAL.VMA pulsed exactly one wire, and both TLB instances saw it.
  if (dut->o_core_tlb_sfence_ctr_o != 1 || dut->o_core_itlb_sfence_ctr_o != 1) {
    reporter->Mismatch("svinval/itlb-invalidate",
                       "the data and instruction TLBs each pulsed once",
                       Dec(dut->o_core_tlb_sfence_ctr_o) + "/" +
                           Dec(dut->o_core_itlb_sfence_ctr_o));
    Fail("svinval/itlb-invalidate", "the by-address SINVAL.VMA did not reach both caches");
  }
  // The code page was installed, invalidated and installed again: the third
  // fetch re-walked, so the instruction TLB dropped the entry.
  if (dut->o_core_itlb_install_ctr_o < 3) {
    reporter->Mismatch("svinval/itlb-invalidate",
                       "the instruction TLB installed the code page twice",
                       Dec(dut->o_core_itlb_install_ctr_o) + " installs");
    Fail("svinval/itlb-invalidate", "the instruction TLB did not re-install after the invalidate");
  }
  // The instruction TLB's hit counter counts the *request* handshake, and a
  // fetch hit is answered by the combinational probe (`o_hit`/`o_hit_pa`) with
  // no request issued, so it is not evidence here. The install counter and the
  // walk's PTE reads below are.
  // The walk's PTE reads are on the data port: 3 levels, twice (before and after
  // the invalidate). A hit is the absence of a PTE read, so this is the second,
  // independent proof that the entry was dropped.
  uint64_t pte_reads = 0;
  for (const auto& t : run.harness->data_txns()) {
    if (t[1] == 0 && IsVxcWalkAddr(t[0])) pte_reads++;
  }
  (*comparisons)++;
  if (pte_reads < 6) {
    reporter->Mismatch("svinval/itlb-invalidate", "6 PTE reads (two 3-level walks)",
                       Dec(pte_reads) + " reads");
    Fail("svinval/itlb-invalidate", "the code page was not walked twice");
  }
  if (Debug()) {
    std::printf("  [itlb] dtlb_sfence=%u itlb_sfence=%u itlb_install=%u itlb_hit=%u pte_reads=%llu\n",
                dut->o_core_tlb_sfence_ctr_o, dut->o_core_itlb_sfence_ctr_o,
                dut->o_core_itlb_install_ctr_o, dut->o_core_itlb_hit_ctr_o,
                (unsigned long long)pte_reads);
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
  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_core_tb dut;

  std::string detail;
  bool passed = true;
  uint64_t comparisons = 0;
  try {
    dut.clk = 0;
    dut.rst = 0;
    dut.eval();

    // SINVAL.VMA's semantics are the privileged specification's, so a profile
    // without S-mode has no supervisor to run it from; the case says so rather
    // than pretending to check it.
    if (dut.o_geom_has_s_o == 0 || dut.o_geom_has_u_o == 0) {
      detail = "profile has no S/U-mode";
      reporter.Check(true, "the profile has no S-mode and no U-mode: nothing to check");
      dut.final();
      return reporter.Finish("PASS", detail);
    }

    RunNormal(&dut, &reporter, &comparisons);
    // funct7 0001100 with rs2=2: reserved (only rs2 0 and 1 are defined).
    RunReserved(&dut, &reporter, &comparisons, 0x18200073u, "svinval/reserved-0c");
    // funct7 0001011 with rd=1: reserved (SINVAL.VMA's rd must be 0).
    RunReserved(&dut, &reporter, &comparisons, 0x160000F3u, "svinval/reserved-0b");
    RunUMode(&dut, &reporter, &comparisons);
    RunTvmSinval(&dut, &reporter, &comparisons);
    RunTvmOrderingLegal(&dut, &reporter, &comparisons);
    RunInvalidate(&dut, &reporter, &comparisons);
    RunItlb(&dut, &reporter, &comparisons);

    detail = "comparisons=" + Dec(comparisons) + " checks=" + Dec(reporter.checks()) +
             " seed=" + Dec(options.seed);
  } catch (const std::exception& f) {
    reporter.Mismatch("run", "every Svinval instruction matches the ratified rules",
                      "contract violated");
    passed = false;
    detail = "contract violated: " + std::string(f.what());
  }

  dut.final();
  reporter.Check(passed, "no contract violation");
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
