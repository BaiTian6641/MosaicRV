// ============================================================================
// tb_core_sret_target.cpp -- CASE=hypervisor.sret_target, work package I-097.
//
// ------------------------------------------------------------------ the bug
//
// SRET's return target is re-derived from the *live* virtualization mode. The
// SRET's architectural effect -- the privilege and V it writes -- lands in the
// cycle the system macro's completion is accepted by the CSR file, but the
// redirect that restarts the front end is requested from that instruction's
// retirement and the redirect arbiter latches its PC a further cycle on, two
// cycles after the mode already flipped. With a combinational
//
//     assign sret_target_o = v_q ? vsepc_q : sepc_q;
//
// an SRET executed in HS-mode that returns into VS-mode therefore reads the VS
// exception PC -- vsepc, which an HS-mode return never wrote, and which resets
// to zero -- instead of the HS sepc it must resume at. The front end is then
// redirected to PC 0 and faults.
//
// No case in the tree exercised SRET from HS into VS, which is why every V=1
// end-to-end case stayed blocked behind it. MRET is unaffected: mepc has no V
// dependence. The fix latches the target on the return's own commit, in the
// mode the return executes in.
//
// ------------------------------------------------------------- the experiment
//
// One program, three modes, two return targets:
//
//   M  -- PMP, mtvec, then MRET into HS (mstatus.MPP=S, MPV=0).
//   HS -- hstatus.SPV=1, sstatus.SPP=1, sepc=kVsA, then SRET.
//          The return must enter VS at kVsA. This is the failing transition.
//   VS -- store magic A; then (in VS) sstatus.SPP=1, sepc=kVsB (the VS sub-
//          stitution), SRET again. This return stays in VS, so the pre-fix
//          combinational read was accidentally right for it -- it is the
//          control that the latch did not break the VS half.
//   VS'-- store magic B, park.
//
// Both VS-stage roots are Bare, so the VS code runs untranslated and the only
// thing under test is where the two SRETs went. The harness records every
// fetch redirect and the two signature words; the PASS condition is that both
// magics committed, the HS->VS redirect named kVsA and the VS->VS redirect
// named kVsB, and no trap was taken.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <map>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vmosaic_core_tb.h"
#include "bus_reset_gate.h"
#include "mosaic_platform.h"
#include "memory_model.h"
#include "sim_common.h"

using mosaic::AccessStatus;
using mosaic::MemoryModel;

namespace {

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

std::string U64(uint64_t v) { return mosaic::Hex(v); }
std::string Dec(uint64_t v) { return std::to_string(v); }
bool Trace() { return std::getenv("SRET_DEBUG") != nullptr; }

// ------------------------------------------------------------- physical layout
constexpr uint64_t kRamBase = MOSAIC_RAM_BASE;      // 0x8000_0000
constexpr uint64_t kRamEnd  = kRamBase + MOSAIC_RAM_SIZE;

constexpr uint64_t kProgM   = kRamBase + 0x0000;    // M-mode boot
constexpr uint64_t kMHandler = kRamBase + 0x0100;   // M-mode trap handler
constexpr uint64_t kProgHS  = kRamBase + 0x0200;    // HS-mode code
constexpr uint64_t kVsA     = kRamBase + 0x0300;    // VS entry (first SRET)
constexpr uint64_t kVsB     = kRamBase + 0x0400;    // VS return (second SRET)
constexpr uint64_t kSigA    = kRamBase + 0x0800;    // first magic
constexpr uint64_t kSigB    = kRamBase + 0x0808;    // second magic

constexpr uint64_t kMagicA = 0x5E7A0001ull;
constexpr uint64_t kMagicB = 0x5E7B0002ull;

// ------------------------------------------------------------------- CSRs
constexpr uint32_t kCsrSstatus = 0x100, kCsrSepc = 0x141,
                   kCsrMstatus = 0x300, kCsrMtvec = 0x305, kCsrMepc = 0x341,
                   kCsrHstatus = 0x600, kCsrPmpcfg0 = 0x3A0, kCsrPmpaddr0 = 0x3B0;

// ------------------------------------------------------------- encoding
uint32_t EncR(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd,
              uint32_t op) {
  return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
}
uint32_t EncI(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return ((static_cast<uint32_t>(imm) & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) |
         (rd << 7) | op;
}
uint32_t EncS(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) {
  const uint32_t u = static_cast<uint32_t>(imm) & 0xFFF;
  return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) |
         ((u & 0x1F) << 7) | op;
}
uint32_t Lui(uint32_t rd, uint32_t imm20) { return (imm20 << 12) | (rd << 7) | 0x37; }
uint32_t Addi(uint32_t rd, uint32_t rs1, int32_t imm) { return EncI(imm, rs1, 0, rd, 0x13); }
uint32_t Or(uint32_t rd, uint32_t rs1, uint32_t rs2) { return EncR(0, rs2, rs1, 6, rd, 0x33); }
uint32_t Slli(uint32_t rd, uint32_t rs1, uint32_t sh) { return EncI(static_cast<int32_t>(sh), rs1, 1, rd, 0x13); }
uint32_t Srli(uint32_t rd, uint32_t rs1, uint32_t sh) { return EncI(static_cast<int32_t>(sh), rs1, 5, rd, 0x13); }
uint32_t Sd(uint32_t rs2, uint32_t rs1, int32_t imm) { return EncS(imm, rs2, rs1, 3, 0x23); }
uint32_t Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) { return EncI(static_cast<int32_t>(csr), rs1, 1, rd, 0x73); }
uint32_t Mret() { return EncI(0x302, 0, 0, 0, 0x73); }
uint32_t Sret() { return EncI(0x102, 0, 0, 0, 0x73); }
uint32_t Jal(uint32_t rd, int32_t off) {
  const uint32_t o = static_cast<uint32_t>(off) & 0x1FFFFF;
  return (((o >> 20) & 1) << 31) | (((o >> 1) & 0x3FF) << 21) | (((o >> 11) & 1) << 20) |
         (((o >> 12) & 0xFF) << 12) | (rd << 7) | 0x6F;
}

struct Emitter {
  std::map<uint64_t, uint32_t>* img;
  uint64_t pc;
  void W(uint32_t word) { (*img)[pc] = word; pc += 4; }
  void Li32(uint32_t rd, uint32_t v) {
    const uint32_t hi = (v + 0x800u) >> 12;
    const int32_t lo = static_cast<int32_t>(v & 0xFFFu) - ((v & 0x800u) ? 0x1000 : 0);
    W(Lui(rd, hi & 0xFFFFFu));
    W(Addi(rd, rd, lo));
    W(Slli(rd, rd, 32));
    W(Srli(rd, rd, 32));
  }
  void Li(uint32_t rd, uint64_t value) {
    if (value <= 0xFFFFFFFFull) { Li32(rd, static_cast<uint32_t>(value)); return; }
    Li32(rd, static_cast<uint32_t>(value >> 32));
    W(Slli(rd, rd, 32));
    Li32(31u, static_cast<uint32_t>(value & 0xFFFFFFFFull));
    W(Or(rd, rd, 31u));
  }
};

void BuildImage(std::map<uint64_t, uint32_t>* img) {
  // ------------------------------------------------------------------ M-mode
  {
    Emitter e{img, kProgM};
    e.Li(5, kMHandler);            e.W(Csrrw(0, kCsrMtvec, 5));
    // One unlocked TOR PMP entry over [0, end of RAM) with R/W/X, so a VS-mode
    // fetch of its own code is permitted and the experiment measures the return
    // target rather than protection.
    e.Li(5, 0x0F);                 e.W(Csrrw(0, kCsrPmpcfg0, 5));
    e.Li(5, kRamEnd >> 2);         e.W(Csrrw(0, kCsrPmpaddr0, 5));
    // MRET into HS: MPP=S, MPV=0 (mstatus resets to zero, so MPV is already 0).
    e.Li(5, kProgHS);              e.W(Csrrw(0, kCsrMepc, 5));
    e.Li(5, 0x800);                e.W(Csrrw(0, kCsrMstatus, 5));
    e.W(Mret());
    e.W(Jal(0, 0));
  }
  // The M-mode handler just parks. If anything traps, the harness sees the
  // trap stream and this program never stores its magics.
  { Emitter e{img, kMHandler}; e.W(Jal(0, 0)); }
  // -------------------------------------------------------------------- HS
  {
    Emitter e{img, kProgHS};
    e.Li(5, 0x80);                 e.W(Csrrw(0, kCsrHstatus, 5));   // SPV=1
    e.Li(5, 0x100);                e.W(Csrrw(0, kCsrSstatus, 5));   // SPP=1
    e.Li(5, kVsA);                 e.W(Csrrw(0, kCsrSepc, 5));      // HS sepc
    e.W(Sret());                   // -> VS at kVsA (the transition under test)
    e.W(Jal(0, 0));
  }
  return;
}

}  // namespace

// The two VS bodies need their magic in a register, so they are emitted in one
// place after the register is set. Kept separate from BuildImage above so the
// emit order is explicit at the point it matters.
namespace {

void EmitVsA(std::map<uint64_t, uint32_t>* img) {
  Emitter e{img, kVsA};
  e.Li(6, kMagicA);
  e.Li(5, kSigA);                e.W(Sd(6, 5, 0));
  // VS-mode SRET: at V=1 the S-mode CSR addresses substitute to the VS file, so
  // this writes vsstatus/vsepc -- the architecturally correct spelling.
  e.Li(5, 0x100);                e.W(Csrrw(0, kCsrSstatus, 5));   // SPP=1
  e.Li(5, kVsB);                 e.W(Csrrw(0, kCsrSepc, 5));      // -> vsepc
  e.W(Sret());                   // stays in VS, target vsepc
  e.W(Jal(0, 0));
}

void EmitVsB(std::map<uint64_t, uint32_t>* img) {
  Emitter e{img, kVsB};
  e.Li(6, kMagicB);
  e.Li(5, kSigB);                e.W(Sd(6, 5, 0));
  e.W(Jal(0, 0));
}

// ------------------------------------------------------- 64-bit memory access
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
bool MemWrite8(MemoryModel* mem, uint64_t addr, uint64_t value, uint32_t wstrb) {
  uint64_t window = 0;
  if (!MemRead8(mem, addr, &window)) return false;
  for (unsigned i = 0; i < 8; i++) {
    if (((wstrb >> i) & 1u) != 0u) {
      window = (window & ~(UINT64_C(0xff) << (8 * i))) |
               (((value >> (8 * i)) & 0xffull) << (8 * i));
    }
  }
  return mem->Write(addr, 8, window) == AccessStatus::kOk;
}

uint64_t ReadInsnBytes(const std::map<uint64_t, uint32_t>& img, uint64_t addr, unsigned n) {
  uint64_t value = 0;
  for (unsigned i = 0; i < n && i < 8; i++) {
    const uint64_t byte_addr = addr + i;
    const uint64_t word_addr = byte_addr & ~UINT64_C(3);
    auto it = img.find(word_addr);
    const uint32_t word = (it == img.end()) ? 0x0000006Fu : it->second;
    value |= static_cast<uint64_t>((word >> (8 * (byte_addr & 3))) & 0xFFu) << (8 * i);
  }
  return value;
}

struct Redir { uint64_t cycle = 0; uint64_t pc = 0; };
struct TrapObs { uint64_t cause = 0; uint64_t tval = 0; uint64_t epc = 0; };

class Harness {
 public:
  Harness(Vmosaic_core_tb* dut, MemoryModel* mem, std::map<uint64_t, uint32_t>* img)
      : dut_(dut), mem_(mem), img_(img) {}

  uint64_t cycles() const { return cycles_; }
  const std::vector<Redir>& redirects() const { return redirects_; }
  const std::vector<TrapObs>& traps() const { return traps_; }
  // Whether a fetch redirect named this PC. The SRET's effect is exactly such a
  // redirect, so the check does not depend on which cycle it landed in.
  bool saw_redirect(uint64_t pc) const {
    for (const Redir& r : redirects_) {
      if (r.pc == pc) return true;
    }
    return false;
  }
  // The redirect a pre-fix build would produce instead: a return that read the
  // VS file from HS and resumed at vsepc's reset value.
  bool saw_redirect_to_zero() const { return saw_redirect(0); }

  void Reset(int n) { for (int i = 0; i < n; i++) Cycle(true); }

  void Cycle(bool rst) {
    dut_->rst = rst ? 1 : 0;
    dut_->cache_en_i = 0;
    dut_->fab_dyn_i = 0;
    dut_->loc_llb_en_i = 0;
    dut_->loc_pf_en_i = 0;
    dut_->loc_pf_conf_thresh_i = 0;
    dut_->loc_snoop_all_i = 0;
    dut_->lane_quota_req_i = 0;
    dut_->lane_quota_val_i = 0;
    dut_->vec_coalesce_dis_i = 0;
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
      dut_->imem_rsp_len_i = imem_ready_.front().len;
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
    // The standalone PTW and TLB DUTs beside the core are parked.
    dut_->ptw_xl_valid_i = 0; dut_->ptw_xl_va_i = 0; dut_->ptw_xl_kind_i = 0;
    dut_->ptw_xl_priv_i = 0; dut_->ptw_xl_mode_i = 0; dut_->ptw_xl_ppn_i = 0;
    dut_->ptw_xl_sum_i = 0; dut_->ptw_xl_mxr_i = 0; dut_->ptw_xl_cancel_i = 0;
    dut_->ptw_xl_rsp_ready_i = 1;
    dut_->ptw_mem_req_ready_i = 1; dut_->ptw_mem_rsp_valid_i = 0;
    dut_->ptw_mem_rsp_rdata_i = 0; dut_->ptw_mem_rsp_fault_i = 0;
    dut_->tlb_xl_valid_i = 0; dut_->tlb_xl_va_i = 0; dut_->tlb_xl_kind_i = 0;
    dut_->tlb_xl_priv_i = 0; dut_->tlb_xl_mode_i = 0; dut_->tlb_xl_ppn_i = 0;
    dut_->tlb_xl_asid_i = 0; dut_->tlb_xl_sum_i = 0; dut_->tlb_xl_mxr_i = 0;
    dut_->tlb_xl_cancel_i = 0; dut_->tlb_xl_rsp_ready_i = 1;
    dut_->tlb_sfence_valid_i = 0; dut_->tlb_sfence_va_i = 0;
    dut_->tlb_sfence_has_va_i = 0; dut_->tlb_sfence_asid_i = 0;
    dut_->tlb_sfence_has_asid_i = 0; dut_->tlb_satp_write_i = 0;
    dut_->tlb_mem_req_ready_i = 1; dut_->tlb_mem_rsp_valid_i = 0;
    dut_->tlb_mem_rsp_rdata_i = 0; dut_->tlb_mem_rsp_fault_i = 0;
    // The redirect arbiter, the external-write port and the cache-line bridge.
    dut_->arb_req_valid0_i = 0; dut_->arb_req_valid1_i = 0;
    dut_->arb_req_pc0_i = 0; dut_->arb_req_pc1_i = 0;
    dut_->arb_req_idx0_i = 0; dut_->arb_req_idx1_i = 0;
    dut_->arb_req_gen0_i = 0; dut_->arb_req_gen1_i = 0;
    dut_->arb_req_taken0_i = 0; dut_->arb_req_taken1_i = 0;
    dut_->arb_head_valid_i = 0; dut_->arb_head_index_i = 0;
    dut_->arb_head_gen_i = 0; dut_->arb_head_occupied_i = 0;
    dut_->arb_head_retire_i = 0;
    dut_->ext_write_valid_i = 0; dut_->ext_write_addr_i = 0; dut_->ext_write_bytes_i = 0;
    dut_->cb_cpu_req_valid_i = 0; dut_->cb_cpu_req_we_i = 0; dut_->cb_cpu_req_addr_i = 0;
    dut_->cb_cpu_req_size_i = 0; dut_->cb_cpu_req_wstrb_i = 0; dut_->cb_cpu_req_wdata_i = 0;
    dut_->cb_cpu_req_amo_i = 0; dut_->cb_flush_i = 0;
    dut_->cb_mem_req_ready_i = 1; dut_->cb_mem_rsp_valid_i = 0;
    dut_->cb_mem_rsp_rdata_i = 0; dut_->cb_mem_rsp_fault_i = 0;
    dut_->cb_dbg_index_i = 0;

    dut_->clk = 0;
    dut_->eval();

    if (!rst) {
      if (dut_->o_trap_valid_o != 0) {
        TrapObs t;
        t.cause = dut_->o_trap_cause_o;
        t.tval = dut_->o_trap_tval_o;
        t.epc = dut_->o_trap_epc_o;
        traps_.push_back(t);
        if (Trace()) {
          std::printf("    [trap] cycle=%llu cause=%s tval=%s epc=%s priv=%u v=%u\n",
                      static_cast<unsigned long long>(cycles_), U64(t.cause).c_str(),
                      U64(t.tval).c_str(), U64(t.epc).c_str(),
                      static_cast<unsigned>(dut_->o_priv_o),
                      static_cast<unsigned>(dut_->o_v_o));
        }
      }
      if (dut_->o_redirect_valid_o != 0) {
        Redir r;
        r.cycle = cycles_;
        r.pc = dut_->o_redirect_pc_o;
        redirects_.push_back(r);
        if (Trace()) {
          std::printf("    [redirect] cycle=%llu pc=%s priv=%u v=%u\n",
                      static_cast<unsigned long long>(cycles_), U64(r.pc).c_str(),
                      static_cast<unsigned>(dut_->o_priv_o),
                      static_cast<unsigned>(dut_->o_v_o));
        }
      }
    }

    const bool imem_accept = bus_reset_.MayAccept(
        rst, (dut_->imem_req_valid_o != 0) && (dut_->imem_req_ready_i != 0));
    const bool dmem_accept = bus_reset_.MayAccept(
        rst, (dut_->dmem_req_valid_o != 0) && (dut_->dmem_req_ready_i != 0));
    const bool imem_pop = bus_reset_.MayDeliver(rst) &&
                          (dut_->imem_rsp_valid_i != 0) && (dut_->imem_rsp_ready_o != 0);
    const bool dmem_pop = bus_reset_.MayDeliver(rst) &&
                          (dut_->dmem_rsp_valid_i != 0) && (dut_->dmem_rsp_ready_o != 0);
    const uint64_t imem_addr = dut_->imem_req_addr_o;
    const uint64_t imem_id = dut_->imem_req_id_o;
    const uint64_t imem_epoch = dut_->imem_req_epoch_o;
    const uint32_t imem_size = static_cast<uint32_t>(dut_->imem_req_size_o);
    const uint64_t dmem_addr = dut_->dmem_req_addr_o;
    const uint64_t dmem_wdata = dut_->dmem_req_wdata_o;
    const bool dmem_we = dut_->dmem_req_we_o != 0;
    const uint32_t dmem_wstrb = static_cast<uint32_t>(dut_->dmem_req_wstrb_o);

    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();
    ++cycles_;

    if (imem_pop) imem_ready_.pop_front();
    if (dmem_pop) dmem_ready_.pop_front();
    if (imem_accept) {
      const uint64_t data = ReadInsnBytes(*img_, imem_addr, 1u << (imem_size & 7u));
      ImemRsp r;
      r.word = data;
      r.len = ((data & 3u) == 3u) ? 4 : 2;
      r.id = imem_id;
      r.epoch = imem_epoch;
      imem_ready_.push_back(r);
    }
    if (dmem_accept) {
      Rsp r;
      if (dmem_we) { r.fault = !MemWrite8(mem_, dmem_addr, dmem_wdata, dmem_wstrb); r.rdata = 0; }
      else { r.fault = !MemRead8(mem_, dmem_addr, &r.rdata); if (r.fault) r.rdata = 0; }
      dmem_ready_.push_back(r);
    }
  }

 private:
  struct Rsp { uint64_t rdata = 0; bool fault = false; };
  struct ImemRsp { uint64_t word = 0; uint32_t len = 4; uint64_t id = 0; uint64_t epoch = 0; };
  Vmosaic_core_tb* dut_;
  mosaic::BusResetGate bus_reset_;
  MemoryModel* mem_;
  std::map<uint64_t, uint32_t>* img_;
  uint64_t cycles_ = 0;
  uint64_t mtime_ = 0;
  std::deque<ImemRsp> imem_ready_;
  std::deque<Rsp> dmem_ready_;
  std::vector<Redir> redirects_;
  std::vector<TrapObs> traps_;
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
  Vmosaic_core_tb dut;

  std::string detail;
  bool passed = true;
  try {
    dut.clk = 0;
    dut.rst = 0;
    dut.eval();
    if (dut.o_geom_has_s_o == 0) {
      detail = "profile has no supervisor mode";
      reporter.Check(true, "the profile has no S-mode: nothing to check");
      dut.final();
      return reporter.Finish("PASS", detail);
    }

    MemoryModel mem;
    std::map<uint64_t, uint32_t> img;
    BuildImage(&img);
    EmitVsA(&img);
    EmitVsB(&img);

    Harness h(&dut, &mem, &img);
    h.Reset(8);
    for (uint64_t i = 0; i < 40000; i++) h.Cycle(false);

    uint64_t sig_a = 0, sig_b = 0;
    MemRead8(&mem, kSigA, &sig_a);
    MemRead8(&mem, kSigB, &sig_b);

    const bool vs_a = (sig_a == kMagicA);
    const bool vs_b = (sig_b == kMagicB);
    const bool no_trap = h.traps().empty();
    // The SRET's effect is a fetch redirect naming its return target. The MRET
    // into HS also redirects, to kProgHS, so the target names are the evidence.
    const bool hs_return_ok = h.saw_redirect(kVsA);
    const bool vs_return_ok = h.saw_redirect(kVsB);

    std::printf("  HS->VS SRET redirect to %s: %s\n", U64(kVsA).c_str(),
                hs_return_ok ? "observed" : "MISSING");
    std::printf("  VS->VS SRET redirect to %s: %s\n", U64(kVsB).c_str(),
                vs_return_ok ? "observed" : "MISSING");
    if (h.saw_redirect_to_zero()) {
      std::printf("  (a redirect to PC 0 was also observed -- the pre-fix vsepc read)\n");
    }
    std::printf("  VS->VS SRET : magic A committed=%d, magic B committed=%d\n",
                vs_a ? 1 : 0, vs_b ? 1 : 0);
    std::printf("  traps: %s\n", Dec(h.traps().size()).c_str());
    if (!h.traps().empty()) {
      std::printf("    first trap cause=%s tval=%s epc=%s\n",
                  U64(h.traps()[0].cause).c_str(), U64(h.traps()[0].tval).c_str(),
                  U64(h.traps()[0].epc).c_str());
    }
    std::printf("  redirects observed: %s\n", Dec(h.redirects().size()).c_str());

    if (!vs_a) {
      reporter.Mismatch("sret.vs_entry.magic",
                        "the VS code entered by SRET stores " + U64(kMagicA),
                        "no magic committed (HS->VS SRET did not resume at " +
                            U64(kVsA) + ")");
    }
    if (!hs_return_ok) {
      reporter.Mismatch("sret.vs_entry.target",
                        "a fetch redirect to " + U64(kVsA),
                        "no redirect named " + U64(kVsA) +
                            (h.saw_redirect_to_zero()
                                 ? " (one named PC 0: the live-vsepc read)"
                                 : ""));
    }
    if (!vs_return_ok) {
      reporter.Mismatch("sret.vs_return.target",
                        "a fetch redirect to " + U64(kVsB),
                        "no redirect named " + U64(kVsB));
    }
    if (!vs_b) {
      reporter.Mismatch("sret.vs_return.magic",
                        "the VS-mode SRET stores " + U64(kMagicB),
                        "no magic committed");
    }
    if (!no_trap) {
      reporter.Mismatch("sret.no_trap", "0 traps",
                        Dec(h.traps().size()) + " (cause " +
                            U64(h.traps()[0].cause) + " tval " +
                            U64(h.traps()[0].tval) + ")");
    }
    reporter.Check(vs_a, "SRET from HS into VS resumes at the HS sepc");
    reporter.Check(hs_return_ok,
                   "the fetch redirect after the HS->VS SRET names sepc, not vsepc");
    reporter.Check(vs_b, "SRET executed in VS resumes at vsepc");
    reporter.Check(no_trap, "neither return faults");

    passed = vs_a && vs_b && no_trap && hs_return_ok && vs_return_ok;
    detail = "redirect_to_vs=" + std::string(hs_return_ok ? "yes" : "no") +
             " redirect_to_vs2=" + std::string(vs_return_ok ? "yes" : "no") +
             " magicA=" + (vs_a ? U64(sig_a) : std::string("-")) + " magicB=" +
             (vs_b ? U64(sig_b) : std::string("-")) + " traps=" +
             Dec(h.traps().size());
  } catch (const std::exception& f) {
    reporter.Mismatch("run", "the SRET experiment completes", "contract violated");
    passed = false;
    detail = "contract violated: " + std::string(f.what());
  }

  dut.final();
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
