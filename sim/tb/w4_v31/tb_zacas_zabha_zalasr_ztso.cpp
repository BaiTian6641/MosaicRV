// ============================================================================
// sim/tb/w4_v31/tb_zacas_zabha_zalasr_ztso.cpp -- Wave 13B-5 end-to-end Verilator
// verification of native RV64 Zacas + Zabha + Zalasr + Dynamic Ztso CSR
// (0x7C1) + Smnpm/Ssnpm AGU Pointer Masking on `mosaic_core`.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <map>
#include <string>
#include <vector>

#include "Vmosaic_core_tb.h"
#include "../unit/mem_ref.h"
#include "memory_model.h"
#include "mosaic_platform.h"
#include "sim_common.h"

using mosaic_ref::DataMem;

namespace {

constexpr uint64_t kRamBase = MOSAIC_RESET_VECTOR;  // 0x8000_0000
constexpr uint64_t kToHost  = MOSAIC_TOHOST;        // 0x8000_1000
constexpr uint64_t kFrame   = 0x80002000ull;        // result frame in RAM
constexpr uint64_t kScratch = 0x80003000ull;        // atomic scratch region

constexpr uint64_t kPmpAddr0 = (kRamBase >> 2) | ((1ull << 18) - 1ull);
constexpr uint64_t kPmpCfg0  = 0x1Full;             // NAPOT R|W|X for 2 MiB RAM

constexpr uint32_t kCrMstatus  = 0x300;
constexpr uint32_t kCrMtvec    = 0x305;
constexpr uint32_t kCrMepc     = 0x341;
constexpr uint32_t kCrMcause   = 0x342;
constexpr uint32_t kCrMtval    = 0x343;
constexpr uint32_t kCrSenvcfg  = 0x10A;
constexpr uint32_t kCrMenvcfg  = 0x30A;
constexpr uint32_t kCrPmpcfg0  = 0x3A0;
constexpr uint32_t kCrPmpaddr0 = 0x3B0;
constexpr uint32_t kCrMcfgZtso = 0x7C1;

constexpr uint64_t kMstatusMprvU = (1ull << 17);                // MPRV=1, MPP=U(00)
constexpr uint64_t kMstatusMprvS = (1ull << 17) | (1ull << 11); // MPRV=1, MPP=S(01)
constexpr uint64_t kPmm7         = (2ull << 32);                // PMM=10 (PMLEN=7)

constexpr uint32_t X0 = 0, X1 = 1, T0 = 5, T1 = 6, S0 = 8, S1 = 9,
                   A0 = 10, A1 = 11, A2 = 12, A3 = 13, A4 = 14, A5 = 15,
                   T4 = 29, T5 = 30, T6 = 31;

constexpr uint32_t F3_B = 0, F3_H = 1, F3_W = 2, F3_D = 3, F3_Q = 4;

constexpr uint64_t kMaxCycles   = 400000;
constexpr uint64_t kStallCycles = 40000;
constexpr int      kResetCycles = 4;

struct Failure {
  std::string what;
};

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw Failure{where + ": " + detail};
}

std::string U64(uint64_t v) { return mosaic::Hex(v); }
std::string Dec(uint64_t v) { return std::to_string(v); }

struct BusBeat {
  uint64_t cycle = 0;
  bool     we = false;
  uint64_t addr = 0;
  uint8_t  size = 0;
  uint8_t  wstrb = 0;
  uint64_t wdata = 0;
  bool     amo = false;
  uint8_t  amo_op = 0;
  bool     aq = false;
  bool     rl = false;
};

struct TrapRec {
  uint64_t cause = 0;
  uint64_t tval = 0;
  uint64_t epc = 0;
};

class ProgImage {
 public:
  void Put(uint64_t addr, uint32_t word) { words_[addr] = word; }
  uint32_t Word(uint64_t addr) const {
    auto it = words_.find(addr);
    return (it == words_.end()) ? 0x0000006Fu : it->second;
  }

 private:
  std::map<uint64_t, uint32_t> words_;
};

class Asm {
 public:
  explicit Asm(uint64_t base) : base_(base) {}
  uint64_t pc() const { return base_ + 4ull * words_.size(); }

  static uint32_t R(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3,
                    uint32_t rd, uint32_t op) {
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t I(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd,
                    uint32_t op) {
    return ((static_cast<uint32_t>(imm) & 0xFFFu) << 20) | (rs1 << 15) |
           (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t S(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3,
                    uint32_t op) {
    const uint32_t u = static_cast<uint32_t>(imm);
    return (((u >> 5) & 0x7Fu) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) |
           ((u & 0x1Fu) << 7) | op;
  }
  static uint32_t U(uint32_t imm20, uint32_t rd, uint32_t op) {
    return ((imm20 & 0xFFFFFu) << 12) | (rd << 7) | op;
  }
  static uint32_t Amo(uint32_t f5, uint32_t aq, uint32_t rl, uint32_t f3,
                      uint32_t rd, uint32_t rs1, uint32_t rs2) {
    return 0x2Fu | (rd << 7) | (f3 << 12) | (rs1 << 15) | (rs2 << 20) |
           (rl << 25) | (aq << 26) | (f5 << 27);
  }

  void Emit(uint32_t w) { words_.push_back(w); }
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 0, rd, 0x13)); }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2) { Emit(R(0, rs2, rs1, 6, rd, 0x33)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh) { Emit(I(static_cast<int32_t>(sh), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh) { Emit(I(static_cast<int32_t>(sh), rs1, 5, rd, 0x13)); }
  void Lui(uint32_t rd, uint32_t imm20) { Emit(U(imm20, rd, 0x37)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm) { Emit(I(imm, rs1, 3, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm) { Emit(S(imm, rs2, rs1, 3, 0x23)); }
  void Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1) { Emit(I(static_cast<int32_t>(csr), rs1, 1, rd, 0x73)); }
  void Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1) { Emit(I(static_cast<int32_t>(csr), rs1, 2, rd, 0x73)); }
  void Mret() { Emit(0x30200073u); }
  void JalSelf() { Emit(0x0000006Fu); }

  // Zacas: amocas.{b,h,w,d} rd, rs2, (rs1)  [funct5=00101]
  void Amocas(uint32_t f3, uint32_t aq, uint32_t rl, uint32_t rd, uint32_t rs2, uint32_t rs1) {
    Emit(Amo(0x05u, aq, rl, f3, rd, rs1, rs2));
  }
  // Zabha / Zaamo: amo*.{b,h,w,d} rd, rs2, (rs1)
  void AmoOp(uint32_t f5, uint32_t f3, uint32_t aq, uint32_t rl, uint32_t rd, uint32_t rs2, uint32_t rs1) {
    Emit(Amo(f5, aq, rl, f3, rd, rs1, rs2));
  }
  // Zalasr: l{b,h,w,d}.aq rd, (rs1)  [funct5=00110, rs2=0, aq=1]
  void LasrLoad(uint32_t f3, uint32_t aq, uint32_t rl, uint32_t rd, uint32_t rs1, uint32_t rs2 = 0) {
    Emit(Amo(0x06u, aq, rl, f3, rd, rs1, rs2));
  }
  // Zalasr: s{b,h,w,d}.rl rs2, (rs1) [funct5=00111, rd=0, rl=1]
  void LasrStore(uint32_t f3, uint32_t aq, uint32_t rl, uint32_t rs2, uint32_t rs1, uint32_t rd = 0) {
    Emit(Amo(0x07u, aq, rl, f3, rd, rs1, rs2));
  }

  void Li32(uint32_t rd, uint32_t v) {
    if (v <= 0x7FFu) {
      Addi(rd, 0, static_cast<int32_t>(v));
      return;
    }
    const uint32_t lo = v & 0xFFFu;
    const uint32_t hi = (v + 0x800u) >> 12;
    Lui(rd, hi & 0xFFFFFu);
    Addi(rd, rd, static_cast<int32_t>(lo) - ((lo & 0x800u) ? 0x1000 : 0));
    Slli(rd, rd, 32);
    Srli(rd, rd, 32);
  }

  void Li64(uint32_t rd, uint64_t v, uint32_t scratch) {
    Li32(rd, static_cast<uint32_t>(v >> 32));
    Slli(rd, rd, 32);
    Li32(scratch, static_cast<uint32_t>(v));
    Or(rd, rd, scratch);
  }

  void CodeLabel(const std::string& name) { labels_[name] = pc(); }

  void La(uint32_t rd, const std::string& label) {
    const size_t at = words_.size();
    Emit(U(0, rd, 0x17));
    Addi(rd, rd, 0);
    fixups_.push_back({at, label});
  }

  void Resolve() {
    for (const auto& f : fixups_) {
      const uint64_t here = base_ + 4ull * f.idx;
      const int64_t rel = static_cast<int64_t>(labels_.at(f.label)) -
                          static_cast<int64_t>(here);
      const uint32_t hi = static_cast<uint32_t>((rel + 0x800) >> 12);
      const int32_t lo = static_cast<int32_t>(rel - (static_cast<int64_t>(hi) << 12));
      const uint32_t addi = words_[f.idx + 1];
      const uint32_t rd = (addi >> 7) & 0x1Fu;
      const uint32_t rs1 = (addi >> 15) & 0x1Fu;
      words_[f.idx]     = U(hi, rd, 0x17);
      words_[f.idx + 1] = I(lo, rs1, 0, rd, 0x13);
    }
  }

  void Finish(ProgImage* img) const {
    for (size_t i = 0; i < words_.size(); i++) {
      img->Put(base_ + 4ull * i, words_[i]);
    }
    const uint64_t end = base_ + 4ull * words_.size();
    for (uint64_t addr = end; addr < end + 0x400ull; addr += 4) {
      img->Put(addr, 0x0000006Fu);
    }
  }

 private:
  struct Fixup {
    size_t idx;
    std::string label;
  };
  uint64_t base_;
  std::vector<uint32_t> words_;
  std::map<std::string, uint64_t> labels_;
  std::vector<Fixup> fixups_;
};

class Imem {
 public:
  struct Req {
    uint64_t addr = 0;
    uint32_t id = 0;
    uint32_t epoch = 0;
    uint8_t  size = 2;
  };
  explicit Imem(const ProgImage* img) : img_(img) {}
  bool HasResponse() const { return !ready_.empty(); }
  const Req& Response() const { return ready_.front(); }
  uint64_t ResponseData() const {
    const Req& r = ready_.front();
    if (r.size >= 3) {
      const uint64_t base = r.addr & ~7ull;
      return static_cast<uint64_t>(img_->Word(base)) |
             (static_cast<uint64_t>(img_->Word(base + 4)) << 32);
    }
    return img_->Word(r.addr);
  }
  void Accept(uint64_t addr, uint32_t id, uint32_t epoch, uint8_t size) {
    inflight_.push_back({{addr, id, epoch, size}, 1});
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

 private:
  struct Entry {
    Req req;
    int left = 0;
  };
  const ProgImage* img_;
  std::deque<Entry> inflight_;
  std::deque<Req> ready_;
};

class Harness {
 public:
  Harness(Vmosaic_core_tb* dut, const ProgImage* img, mosaic::MemoryModel* mem,
          const std::string& phase)
      : dut_(dut), imem_(img), dmem_(mem), mem_(mem), phase_(phase) {}

  void EnableCompetingWriter(uint64_t target_addr) {
    compete_en_ = true;
    compete_addr_ = target_addr;
  }

  const std::vector<BusBeat>& beats() const { return beats_; }
  const std::vector<TrapRec>& traps() const { return traps_; }
  uint64_t compete_writes() const { return compete_writes_; }

  void Reset() {
    for (int i = 0; i < kResetCycles; i++) Cycle(true);
  }

  void RunUntilToHost() {
    while (!mem_->finished()) {
      Cycle(false);
    }
    // Drain a few trailing cycles so retirement completes cleanly.
    for (int i = 0; i < 8; i++) Cycle(false);
  }

 private:
  void Cycle(bool rst) {
    if (cycles_ >= kMaxCycles) {
      Fail(phase_, "max cycles exhausted (" + Dec(cycles_) + ")");
    }
    dut_->rst = rst ? 1 : 0;
    dut_->irq_soft_i = 0;
    dut_->irq_timer_i = 0;
    dut_->irq_ext_i = 0;
    dut_->mtime_i = 0x100000000ull + cycles_;
    dut_->fab_dyn_i = 0;
    dut_->cache_en_i = 0;
    dut_->imem_req_ready_i = 1;
    dut_->imem_rsp_valid_i = imem_.HasResponse() ? 1 : 0;
    if (imem_.HasResponse()) {
      const Imem::Req& r = imem_.Response();
      dut_->imem_rsp_rdata_i = imem_.ResponseData();
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = r.id;
      dut_->imem_rsp_epoch_i = r.epoch;
      dut_->imem_rsp_len_i = (r.size >= 3) ? 8 : 4;
    } else {
      dut_->imem_rsp_rdata_i = 0;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = 0;
      dut_->imem_rsp_epoch_i = 0;
      dut_->imem_rsp_len_i = 0;
    }
    dut_->dmem_req_ready_i = 1;
    if (dmem_.HasResponse()) {
      const DataMem::Rsp& r = dmem_.CurrentResponse();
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
    }
    dut_->arb_head_valid_i = 0;
    dut_->arb_head_retire_i = 0;
    dut_->eval();

    if (!rst) {
      if (dut_->o_trap_valid_o != 0) {
        traps_.push_back({dut_->o_trap_cause_o, dut_->o_trap_tval_o, dut_->o_trap_epc_o});
      }
      const uint32_t commit = dut_->o_commit_o;
      if (commit != last_commit_ || dut_->o_trap_valid_o != 0) {
        last_commit_ = commit;
        last_progress_ = cycles_;
      } else if (cycles_ - last_progress_ > kStallCycles) {
        Fail(phase_, "stalled at cycle " + Dec(cycles_));
      }
    }

    if (bus_reset_.MayAccept(rst, (dut_->imem_req_valid_o != 0) &&
                                      (dut_->imem_req_ready_i != 0))) {
      imem_.Accept(dut_->imem_req_addr_o, dut_->imem_req_id_o, dut_->imem_req_epoch_o,
                   dut_->imem_req_size_o);
    }
    if (bus_reset_.MayDeliver(rst) && (dut_->imem_rsp_valid_i != 0) &&
        (dut_->imem_rsp_ready_o != 0)) {
      imem_.PopResponse();
    }
    imem_.Advance();

    const bool dmem_fire = bus_reset_.MayAccept(
        rst, (dut_->dmem_req_valid_o != 0) && (dut_->dmem_req_ready_i != 0));
    if (dmem_fire) {
      BusBeat b;
      b.cycle  = cycles_;
      b.we     = dut_->dmem_req_we_o != 0;
      b.addr   = dut_->dmem_req_addr_o;
      b.size   = dut_->dmem_req_size_o;
      b.wstrb  = dut_->dmem_req_wstrb_o;
      b.wdata  = dut_->dmem_req_wdata_o;
      b.amo    = dut_->dmem_req_amo_o != 0;
      b.amo_op = dut_->dmem_req_amo_op_o;
      b.aq     = dut_->dmem_req_aq_o != 0;
      b.rl     = dut_->dmem_req_rl_o != 0;
      beats_.push_back(b);

      if (compete_en_ && b.amo && b.amo_op == 9 && b.addr == compete_addr_) {
        uint64_t cur = 0;
        (void)mem_->Read(compete_addr_, 8, &cur);
        if (!b.we) {
          cas_rd_inflight_ = true;
          cas_rd_val_ = cur;
        } else {
          if (!cas_rd_inflight_) {
            Fail(phase_, "CAS write without preceding CAS read");
          }
          if (cur != cas_rd_val_) {
            Fail(phase_, "NON-ATOMIC CAS DETECTED: competing write mutated " +
                             U64(compete_addr_) + " from " + U64(cas_rd_val_) +
                             " to " + U64(cur) + " between CAS read and write!");
          }
          cas_rd_inflight_ = false;
        }
      }

      DataMem::Request r;
      r.we    = b.we;
      r.addr  = b.addr;
      r.size  = b.size;
      r.wstrb = b.wstrb;
      r.wdata = b.wdata;
      dmem_.Accept(r, cycles_);
    } else if (!rst && compete_en_ && (dut_->o_mem_lsu_busy_o == 0) &&
               (dut_->dmem_req_valid_o == 0)) {
      // Cooperative competing bus master writes whenever the core releases lock.
      uint64_t cur = 0;
      if (mem_->Read(compete_addr_, 8, &cur) == mosaic::AccessStatus::kOk) {
        const uint64_t next = cur ^ 0x0001000000000000ull;
        (void)mem_->Write(compete_addr_, 8, next);
        ++compete_writes_;
      }
    }

    if (bus_reset_.MayDeliver(rst) && (dut_->dmem_rsp_valid_i != 0) &&
        (dut_->dmem_rsp_ready_o != 0)) {
      dmem_.PopResponse();
    }
    dmem_.Advance();

    dut_->clk = 0;
    dut_->eval();
    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();
    ++cycles_;
  }

  Vmosaic_core_tb* dut_;
  Imem imem_;
  DataMem dmem_;
  mosaic::MemoryModel* mem_;
  mosaic::BusResetGate bus_reset_;
  std::string phase_;
  uint64_t cycles_ = 0;
  uint32_t last_commit_ = 0;
  uint64_t last_progress_ = 0;
  std::vector<BusBeat> beats_;
  std::vector<TrapRec> traps_;
  bool compete_en_ = false;
  uint64_t compete_addr_ = 0;
  bool cas_rd_inflight_ = false;
  uint64_t cas_rd_val_ = 0;
  uint64_t compete_writes_ = 0;
};

void EmitSkipTrapHandler(Asm* a) {
  // Trap handler: record mcause and mtval into [S0 + 0], [S0 + 8], advance S0 += 16,
  // bump mepc += 4, return via mret (preserving M-mode execution for fault tests).
  a->CodeLabel("handler");
  a->Csrrs(T4, kCrMcause, X0);
  a->Csrrs(T5, kCrMtval, X0);
  a->Sd(T4, S0, 0);
  a->Sd(T5, S0, 8);
  a->Addi(S0, S0, 16);
  a->Csrrs(T4, kCrMepc, X0);
  a->Addi(T4, T4, 4);
  a->Csrrw(X0, kCrMepc, T4);
  a->Mret();
}

void EmitToHost(Asm* a) {
  a->Li32(T0, static_cast<uint32_t>(kToHost));
  a->Addi(T1, X0, 1);
  a->Sd(T1, T0, 0);
  a->JalSelf();
}

void CheckEq(const std::string& where, uint64_t got, uint64_t exp) {
  if (got != exp) {
    Fail(where, "got " + U64(got) + ", expected " + U64(exp));
  }
}

uint64_t ReadMem64(mosaic::MemoryModel* mem, uint64_t addr) {
  uint64_t v = 0;
  if (mem->Read(addr, 8, &v) != mosaic::AccessStatus::kOk) {
    Fail("ReadMem64", "failed to load " + U64(addr));
  }
  return v;
}

void WriteMem64(mosaic::MemoryModel* mem, uint64_t addr, uint64_t val) {
  if (mem->Write(addr, 8, val) != mosaic::AccessStatus::kOk) {
    Fail("WriteMem64", "failed to store " + U64(addr));
  }
}

// ============================================================================
// Scenario 1: Zacas (amocas.{b,h,w,d}) hit, miss (zero store leak), rd=x0,
//             fault priority (misaligned & PMP), and competing-writer atomicity
// ============================================================================
void TestZacas(Vmosaic_core_tb* dut) {
  ProgImage img;
  mosaic::MemoryModel mem;
  Asm a(kRamBase);

  // Plant initial doublewords in scratch slots
  const uint64_t kSlotB    = kScratch + 0x00;  // byte tests
  const uint64_t kSlotH    = kScratch + 0x08;  // halfword tests
  const uint64_t kSlotW    = kScratch + 0x10;  // word tests
  const uint64_t kSlotD    = kScratch + 0x18;  // doubleword tests
  const uint64_t kSlotX0   = kScratch + 0x20;  // rd == x0 test
  const uint64_t kSlotMiss = kScratch + 0x28;  // dedicated compare-miss zero-write check
  const uint64_t kSlotComp = kScratch + 0x30;  // competing-writer atomicity slot

  WriteMem64(&mem, kSlotB, 0x1122334455807788ull);
  WriteMem64(&mem, kSlotH, 0xAAAABBBB8001DDDDull);
  WriteMem64(&mem, kSlotW, 0x8765432112345678ull);
  WriteMem64(&mem, kSlotD, 0xFEDCBA9876543210ull);
  WriteMem64(&mem, kSlotX0, 0x0000000000000000ull);
  WriteMem64(&mem, kSlotMiss, 0xCAFEBABE13579BDFull);
  WriteMem64(&mem, kSlotComp, 0x0000000011111111ull);

  a.La(T0, "handler");
  a.Csrrw(X0, kCrMtvec, T0);
  // PMP entry 0 covers RAM for U-mode MPRV test later
  a.Li32(T0, static_cast<uint32_t>(kPmpAddr0));
  a.Csrrw(X0, kCrPmpaddr0, T0);
  a.Li32(T0, static_cast<uint32_t>(kPmpCfg0));
  a.Csrrw(X0, kCrPmpcfg0, T0);

  a.Li32(S0, static_cast<uint32_t>(kFrame + 0x100));  // trap log pointer
  a.Li32(S1, static_cast<uint32_t>(kFrame));          // result frame

  // 1a. amocas.b HIT at lane 2 (old byte = 0x80 -> sext = 0xFFFF...FF80)
  // Upper bits of rd (0xDEADBEEF...80) must be ignored in byte compare!
  a.Li32(A0, static_cast<uint32_t>(kSlotB + 2));
  a.Li64(A1, 0xDEADBEEFCAFE0080ull, T6);  // expected (low byte 0x80)
  a.Li64(A2, 0x5555555555555542ull, T6);  // swap (low byte 0x42)
  a.Amocas(F3_B, 1, 0, A1, A2, A0);       // amocas.b.aq a1, a2, (a0)
  a.Sd(A1, S1, 0);

  // 1b. amocas.h HIT at lane 2 (old half = 0x8001 -> sext = 0xFFFF...8001)
  a.Li32(A0, static_cast<uint32_t>(kSlotH + 2));
  a.Li64(A1, 0x1234567800008001ull, T6);
  a.Li64(A2, 0x000000000000BEEFull, T6);
  a.Amocas(F3_H, 0, 1, A1, A2, A0);       // amocas.h.rl a1, a2, (a0)
  a.Sd(A1, S1, 8);

  // 1c. amocas.w HIT at lane 4 (old word = 0x87654321 -> sext = 0xFFFFFFFF87654321)
  a.Li32(A0, static_cast<uint32_t>(kSlotW + 4));
  a.Li64(A1, 0x0000000087654321ull, T6);
  a.Li64(A2, 0x00000000CAFEBABEull, T6);
  a.Amocas(F3_W, 1, 1, A1, A2, A0);       // amocas.w.aqrl a1, a2, (a0)
  a.Sd(A1, S1, 16);

  // 1d. amocas.d HIT
  a.Li32(A0, static_cast<uint32_t>(kSlotD));
  a.Li64(A1, 0xFEDCBA9876543210ull, T6);
  a.Li64(A2, 0x0123456789ABCDEFull, T6);
  a.Amocas(F3_D, 1, 1, A1, A2, A0);
  a.Sd(A1, S1, 24);

  // 1e. amocas.d MISS on kSlotMiss (ZERO write beat must occur!)
  a.Li32(A0, static_cast<uint32_t>(kSlotMiss));
  a.Li64(A1, 0xCAFEBABE13579BDEull, T6);  // differs in LSB
  a.Li64(A2, 0x0000000000000000ull, T6);
  a.Amocas(F3_D, 1, 0, A1, A2, A0);
  a.Sd(A1, S1, 32);

  // 1f. amocas.b MISS on kSlotMiss+1 (old byte = 0x9B -> sext = 0xFFFF...FF9B, zero write!)
  a.Li32(A0, static_cast<uint32_t>(kSlotMiss + 1));
  a.Li64(A1, 0x000000000000009Aull, T6);
  a.Li64(A2, 0x00000000000000FFull, T6);
  a.Amocas(F3_B, 0, 0, A1, A2, A0);
  a.Sd(A1, S1, 40);

  // 1g. amocas.d with rd == x0: HIT (mem==0 -> writes 0x9999...9999, x0 stays 0),
  //     then second amocas.d with rd == x0: MISS (mem!=0 -> unchanged, zero write!)
  a.Li32(A0, static_cast<uint32_t>(kSlotX0));
  a.Li64(A2, 0x1122334455667788ull, T6);
  a.Amocas(F3_D, 0, 0, X0, A2, A0);
  a.Li64(A2, 0x9999999999999999ull, T6);
  a.Amocas(F3_D, 0, 0, X0, A2, A0);
  a.Addi(A3, X0, 0);
  a.Sd(A3, S1, 48);

  // 1h. Competing-writer atomicity check on kSlotComp: load current value, amocas.d
  a.Li32(A0, static_cast<uint32_t>(kSlotComp));
  a.Ld(A1, A0, 0);
  a.Li64(A2, 0x5A5A5A5A5A5A5A5Aull, T6);
  a.Amocas(F3_D, 1, 1, A1, A2, A0);

  // 1i. Fault priority: misaligned amocas.h (+1), amocas.w (+2), amocas.d (+4)
  a.Li32(A0, static_cast<uint32_t>(kSlotD + 1));
  a.Amocas(F3_H, 0, 0, A1, A2, A0);  // trap #0: mcause=6, mtval=kSlotD+1
  a.Li32(A0, static_cast<uint32_t>(kSlotD + 2));
  a.Amocas(F3_W, 0, 0, A1, A2, A0);  // trap #1: mcause=6, mtval=kSlotD+2
  a.Li32(A0, static_cast<uint32_t>(kSlotD + 4));
  a.Amocas(F3_D, 0, 0, A1, A2, A0);  // trap #2: mcause=6, mtval=kSlotD+4

  // 1j. PMP deny on aligned amocas.d (MPRV=1, MPP=U, addr outside 2MiB RAM PMP)
  a.Li32(T0, static_cast<uint32_t>(kMstatusMprvU));
  a.Csrrw(X0, kCrMstatus, T0);
  a.Li32(A0, 0x90000000u);
  a.Amocas(F3_D, 0, 0, A1, A2, A0);  // trap #3: mcause=7, mtval=0x90000000
  a.Csrrw(X0, kCrMstatus, X0);       // clear MPRV

  EmitToHost(&a);
  EmitSkipTrapHandler(&a);
  a.Resolve();
  a.Finish(&img);

  Harness h(dut, &img, &mem, "Zacas");
  h.EnableCompetingWriter(kSlotComp);
  h.Reset();
  h.RunUntilToHost();

  // Verify register return values (sign-extended old)
  CheckEq("amocas.b hit rd",  ReadMem64(&mem, kFrame + 0),  0xFFFFFFFFFFFFFF80ull);
  CheckEq("amocas.h hit rd",  ReadMem64(&mem, kFrame + 8),  0xFFFFFFFFFFFF8001ull);
  CheckEq("amocas.w hit rd",  ReadMem64(&mem, kFrame + 16), 0xFFFFFFFF87654321ull);
  CheckEq("amocas.d hit rd",  ReadMem64(&mem, kFrame + 24), 0xFEDCBA9876543210ull);
  CheckEq("amocas.d miss rd", ReadMem64(&mem, kFrame + 32), 0xCAFEBABE13579BDFull);
  CheckEq("amocas.b miss rd", ReadMem64(&mem, kFrame + 40), 0xFFFFFFFFFFFFFF9Bull);
  CheckEq("amocas rd=x0 stays 0", ReadMem64(&mem, kFrame + 48), 0ull);

  // Verify memory updates & neighboring-byte isolation
  CheckEq("amocas.b mem",    ReadMem64(&mem, kSlotB),    0x1122334455427788ull);
  CheckEq("amocas.h mem",    ReadMem64(&mem, kSlotH),    0xAAAABBBBBEEFDDDDull);
  CheckEq("amocas.w mem",    ReadMem64(&mem, kSlotW),    0xCAFEBABE12345678ull);
  CheckEq("amocas.d mem",    ReadMem64(&mem, kSlotD),    0x0123456789ABCDEFull);
  CheckEq("amocas x0 mem",   ReadMem64(&mem, kSlotX0),   0x1122334455667788ull);
  CheckEq("amocas miss mem", ReadMem64(&mem, kSlotMiss), 0xCAFEBABE13579BDFull);

  // Verify ZERO store leak on compare-miss and ZERO bus beats on faults
  int miss_reads = 0, miss_writes = 0;
  int fault_beats = 0;
  int hit_b_wr = 0, hit_h_wr = 0, hit_w_wr = 0, hit_d_wr = 0;
  for (const auto& b : h.beats()) {
    if (b.addr == kSlotMiss || b.addr == kSlotMiss + 1) {
      if (b.we) ++miss_writes;
      else ++miss_reads;
    }
    if (b.addr == kSlotD + 1 || b.addr == kSlotD + 2 ||
        b.addr == kSlotD + 4 || b.addr == 0x90000000ull) {
      ++fault_beats;
    }
    if (b.addr == kSlotB + 2 && b.we && b.amo && b.amo_op == 9 && b.aq && !b.rl) ++hit_b_wr;
    if (b.addr == kSlotH + 2 && b.we && b.amo && b.amo_op == 9 && !b.aq && b.rl) ++hit_h_wr;
    if (b.addr == kSlotW + 4 && b.we && b.amo && b.amo_op == 9 && b.aq && b.rl)  ++hit_w_wr;
    if (b.addr == kSlotD     && b.we && b.amo && b.amo_op == 9 && b.aq && b.rl)  ++hit_d_wr;
  }
  CheckEq("amocas miss read beats",  miss_reads, 2);
  CheckEq("amocas miss write beats (ZERO store leak)", miss_writes, 0);
  CheckEq("amocas fault bus beats",  fault_beats, 0);
  CheckEq("amocas.b.aq write beat",  hit_b_wr, 1);
  CheckEq("amocas.h.rl write beat",  hit_h_wr, 1);
  CheckEq("amocas.w.aqrl write beat", hit_w_wr, 1);
  CheckEq("amocas.d.aqrl write beat", hit_d_wr, 1);

  // Verify 4 expected traps
  CheckEq("amocas trap count", h.traps().size(), 4);
  CheckEq("trap0 cause (misalign .h)", ReadMem64(&mem, kFrame + 0x100), 6);
  CheckEq("trap0 tval",                ReadMem64(&mem, kFrame + 0x108), kSlotD + 1);
  CheckEq("trap1 cause (misalign .w)", ReadMem64(&mem, kFrame + 0x110), 6);
  CheckEq("trap1 tval",                ReadMem64(&mem, kFrame + 0x118), kSlotD + 2);
  CheckEq("trap2 cause (misalign .d)", ReadMem64(&mem, kFrame + 0x120), 6);
  CheckEq("trap2 tval",                ReadMem64(&mem, kFrame + 0x128), kSlotD + 4);
  CheckEq("trap3 cause (PMP deny)",    ReadMem64(&mem, kFrame + 0x130), 7);
  CheckEq("trap3 tval",                ReadMem64(&mem, kFrame + 0x138), 0x90000000ull);
  if (h.compete_writes() == 0) {
    Fail("Zacas", "competing writer did not execute any interleaved stores");
  }
  std::printf("[PASS] Scenario 1: Zacas amocas.{b,h,w,d} (hit/miss/zero-leak/x0/faults/competing-atomicity, %llu competing writes)\n",
              static_cast<unsigned long long>(h.compete_writes()));
}

// ============================================================================
// Scenario 2: Zabha (all 9 AMO ops x .b and .h with signed/unsigned boundaries)
// ============================================================================
void TestZabha(Vmosaic_core_tb* dut) {
  struct ZCase {
    const char* name;
    uint32_t f5;
    uint32_t f3;
    uint32_t lane;
    uint64_t init_dw;
    uint64_t operand;
    uint64_t exp_rd;
    uint64_t exp_dw;
  };
  const std::vector<ZCase> cases = {
      // Byte (.b) across all 9 ops at varied lanes
      {"amoadd.b",  0x00, F3_B, 1, 0xAABBCCDDEEFF8011ull, 0x01, 0xFFFFFFFFFFFFFF80ull, 0xAABBCCDDEEFF8111ull},
      {"amoswap.b", 0x01, F3_B, 3, 0x11223344FE667788ull, 0x3A, 0xFFFFFFFFFFFFFFFEull, 0x112233443A667788ull},
      {"amoxor.b",  0x04, F3_B, 5, 0x1122A54455667788ull, 0xFF, 0xFFFFFFFFFFFFFFA5ull, 0x11225A4455667788ull},
      {"amoand.b",  0x0C, F3_B, 7, 0xF322334455667788ull, 0x0F, 0xFFFFFFFFFFFFFFF3ull, 0x0322334455667788ull},
      {"amoor.b",   0x08, F3_B, 0, 0x1122334455667750ull, 0x0A, 0x0000000000000050ull, 0x112233445566775Aull},
      {"amomin.b",  0x10, F3_B, 2, 0x1122334455807788ull, 0x01, 0xFFFFFFFFFFFFFF80ull, 0x1122334455807788ull}, // -128 < 1
      {"amomax.b",  0x14, F3_B, 4, 0x112233FF55667788ull, 0x00, 0xFFFFFFFFFFFFFFFFull, 0x1122330055667788ull}, // max(-1,0)=0
      {"amominu.b", 0x18, F3_B, 6, 0x11FF334455667788ull, 0x01, 0xFFFFFFFFFFFFFFFFull, 0x1101334455667788ull}, // minU(255,1)=1
      {"amomaxu.b", 0x1C, F3_B, 7, 0x8022334455667788ull, 0x7F, 0xFFFFFFFFFFFFFF80ull, 0x8022334455667788ull}, // maxU(128,127)=128
      // Halfword (.h) across all 9 ops at lanes 0,2,4,6
      {"amoadd.h",  0x00, F3_H, 0, 0x112233445566FFFFull, 0x0002, 0xFFFFFFFFFFFFFFFFull, 0x1122334455660001ull},
      {"amoswap.h", 0x01, F3_H, 2, 0x1122334480025566ull, 0x1234, 0xFFFFFFFFFFFF8002ull, 0x1122334412345566ull},
      {"amoxor.h",  0x04, F3_H, 4, 0x1122F00F55667788ull, 0xFFFF, 0xFFFFFFFFFFFFF00Full, 0x11220FF055667788ull},
      {"amoand.h",  0x0C, F3_H, 6, 0xCAFE334455667788ull, 0x00FF, 0xFFFFFFFFFFFFCAFEull, 0x00FE334455667788ull},
      {"amoor.h",   0x08, F3_H, 2, 0x112233440F007788ull, 0x00F0, 0x0000000000000F00ull, 0x112233440FF07788ull},
      {"amomin.h",  0x10, F3_H, 4, 0x1122800055667788ull, 0x7FFF, 0xFFFFFFFFFFFF8000ull, 0x1122800055667788ull}, // -32768 < 32767
      {"amomax.h",  0x14, F3_H, 6, 0xFFFF334455667788ull, 0x0001, 0xFFFFFFFFFFFFFFFFull, 0x0001334455667788ull}, // max(-1,1)=1
      {"amominu.h", 0x18, F3_H, 0, 0x1122334455668000ull, 0x7FFF, 0xFFFFFFFFFFFF8000ull, 0x1122334455667FFFull}, // minU(32768,32767)=32767
      {"amomaxu.h", 0x1C, F3_H, 2, 0x1122334400017788ull, 0xFFFF, 0x0000000000000001ull, 0x11223344FFFF7788ull}, // maxU(1,65535)=65535
  };

  ProgImage img;
  mosaic::MemoryModel mem;
  Asm a(kRamBase);
  a.Li32(S1, static_cast<uint32_t>(kFrame));

  for (size_t i = 0; i < cases.size(); i++) {
    const uint64_t slot = kScratch + i * 8;
    WriteMem64(&mem, slot, cases[i].init_dw);
    a.Li32(A0, static_cast<uint32_t>(slot + cases[i].lane));
    a.Li64(A2, cases[i].operand, T6);
    a.AmoOp(cases[i].f5, cases[i].f3, 1, 1, A1, A2, A0);
    a.Sd(A1, S1, static_cast<int32_t>(i * 8));
  }
  EmitToHost(&a);
  a.Finish(&img);

  Harness h(dut, &img, &mem, "Zabha");
  h.Reset();
  h.RunUntilToHost();

  CheckEq("Zabha unexpected traps", h.traps().size(), 0);
  for (size_t i = 0; i < cases.size(); i++) {
    const uint64_t slot = kScratch + i * 8;
    CheckEq(std::string(cases[i].name) + " rd",  ReadMem64(&mem, kFrame + i * 8), cases[i].exp_rd);
    CheckEq(std::string(cases[i].name) + " mem", ReadMem64(&mem, slot),           cases[i].exp_dw);
  }
  std::printf("[PASS] Scenario 2: Zabha all 9 AMO ops x {.b, .h} (%zu cases, exact sign-ext & lane isolation)\n",
              cases.size());
}

// ============================================================================
// Scenario 3: Zalasr (l{b,h,w,d}.aq & s{b,h,w,d}.rl, misalign & reserved traps)
// ============================================================================
void TestZalasr(Vmosaic_core_tb* dut) {
  ProgImage img;
  mosaic::MemoryModel mem;
  Asm a(kRamBase);

  const uint64_t kLdSlot = kScratch + 0x00;
  const uint64_t kStSlot = kScratch + 0x08;
  WriteMem64(&mem, kLdSlot, 0x8182838485868788ull);
  WriteMem64(&mem, kStSlot, 0x1111111111111111ull);

  a.La(T0, "handler");
  a.Csrrw(X0, kCrMtvec, T0);
  a.Li32(S0, static_cast<uint32_t>(kFrame + 0x100));
  a.Li32(S1, static_cast<uint32_t>(kFrame));

  // Valid load-acquire: lb.aq, lh.aq, lw.aq, ld.aq
  a.Li32(A0, static_cast<uint32_t>(kLdSlot + 1));
  a.LasrLoad(F3_B, 1, 0, A1, A0);
  a.Sd(A1, S1, 0);
  a.Li32(A0, static_cast<uint32_t>(kLdSlot + 2));
  a.LasrLoad(F3_H, 1, 0, A1, A0);
  a.Sd(A1, S1, 8);
  a.Li32(A0, static_cast<uint32_t>(kLdSlot + 4));
  a.LasrLoad(F3_W, 1, 0, A1, A0);
  a.Sd(A1, S1, 16);
  a.Li32(A0, static_cast<uint32_t>(kLdSlot));
  a.LasrLoad(F3_D, 1, 1, A1, A0);  // ld.aqrl
  a.Sd(A1, S1, 24);

  // Valid store-release: sb.rl, sh.rl, sw.rl, sd.rl
  a.Li32(A0, static_cast<uint32_t>(kStSlot + 1));
  a.Li32(A2, 0xAAu);
  a.LasrStore(F3_B, 0, 1, A2, A0);
  a.Li32(A0, static_cast<uint32_t>(kStSlot + 2));
  a.Li32(A2, 0xBBCCu);
  a.LasrStore(F3_H, 0, 1, A2, A0);
  a.Li32(A0, static_cast<uint32_t>(kStSlot + 4));
  a.Li32(A2, 0xDDEEFF00u);
  a.LasrStore(F3_W, 1, 1, A2, A0);  // sw.aqrl
  // Store full dword to kStSlot + 8
  a.Li32(A0, static_cast<uint32_t>(kStSlot + 8));
  a.Li64(A2, 0x0123456789ABCDEFull, T6);
  a.LasrStore(F3_D, 0, 1, A2, A0);

  // Misaligned load-acquire (cause 4) and store-release (cause 6)
  a.Li32(A0, static_cast<uint32_t>(kLdSlot + 1));
  a.LasrLoad(F3_H, 1, 0, A1, A0);   // trap #0: cause=4
  a.Li32(A0, static_cast<uint32_t>(kLdSlot + 2));
  a.LasrLoad(F3_W, 1, 0, A1, A0);   // trap #1: cause=4
  a.Li32(A0, static_cast<uint32_t>(kStSlot + 4));
  a.LasrStore(F3_D, 0, 1, A2, A0);  // trap #2: cause=6

  // Illegal reserved Zalasr encodings (all must trap cause 2):
  a.Li32(A0, static_cast<uint32_t>(kLdSlot));
  a.LasrLoad(F3_D, 0, 0, A1, A0);       // trap #3: aq=0 illegal
  a.LasrLoad(F3_D, 1, 0, A1, A0, A2);   // trap #4: rs2!=0 illegal
  a.LasrStore(F3_D, 0, 0, A2, A0);      // trap #5: rl=0 illegal
  a.LasrStore(F3_D, 0, 1, A2, A0, A1);  // trap #6: rd!=0 illegal

  EmitToHost(&a);
  EmitSkipTrapHandler(&a);
  a.Resolve();
  a.Finish(&img);

  Harness h(dut, &img, &mem, "Zalasr");
  h.Reset();
  h.RunUntilToHost();

  CheckEq("lb.aq rd", ReadMem64(&mem, kFrame + 0),  0xFFFFFFFFFFFFFF87ull);
  CheckEq("lh.aq rd", ReadMem64(&mem, kFrame + 8),  0xFFFFFFFFFFFF8586ull);
  CheckEq("lw.aq rd", ReadMem64(&mem, kFrame + 16), 0xFFFFFFFF81828384ull);
  CheckEq("ld.aq rd", ReadMem64(&mem, kFrame + 24), 0x8182838485868788ull);
  CheckEq("sb/sh/sw.rl mem", ReadMem64(&mem, kStSlot),     0xDDEEFF00BBCCAA11ull);
  CheckEq("sd.rl mem",       ReadMem64(&mem, kStSlot + 8), 0x0123456789ABCDEFull);

  int aq_loads = 0, rl_stores = 0;
  for (const auto& b : h.beats()) {
    if (!b.we && !b.amo && b.aq &&
        (b.addr == kLdSlot || b.addr == kLdSlot + 1 || b.addr == kLdSlot + 2 || b.addr == kLdSlot + 4)) {
      ++aq_loads;
    }
    if (b.we && !b.amo && b.rl &&
        (b.addr == kStSlot + 1 || b.addr == kStSlot + 2 || b.addr == kStSlot + 4 || b.addr == kStSlot + 8)) {
      ++rl_stores;
    }
  }
  CheckEq("Zalasr aq load beats",  aq_loads, 4);
  CheckEq("Zalasr rl store beats", rl_stores, 4);

  CheckEq("Zalasr trap count", h.traps().size(), 7);
  CheckEq("Zalasr trap0 lh.aq misalign", ReadMem64(&mem, kFrame + 0x100), 4);
  CheckEq("Zalasr trap1 lw.aq misalign", ReadMem64(&mem, kFrame + 0x110), 4);
  CheckEq("Zalasr trap2 sd.rl misalign", ReadMem64(&mem, kFrame + 0x120), 6);
  CheckEq("Zalasr trap3 aq=0 illegal",   ReadMem64(&mem, kFrame + 0x130), 2);
  CheckEq("Zalasr trap4 rs2!=0 illegal", ReadMem64(&mem, kFrame + 0x140), 2);
  CheckEq("Zalasr trap5 rl=0 illegal",   ReadMem64(&mem, kFrame + 0x150), 2);
  CheckEq("Zalasr trap6 rd!=0 illegal",  ReadMem64(&mem, kFrame + 0x160), 2);
  std::printf("[PASS] Scenario 3: Zalasr l{b,h,w,d}.aq & s{b,h,w,d}.rl (aq/rl bus flags, sign-ext, misalign & illegal traps)\n");
}

// ============================================================================
// Scenario 4: Dynamic Per-Hart Ztso CSR (0x7C1) toggle, WARL, bus ordering,
//             and U-mode access trap
// ============================================================================
void TestZtsoCsr(Vmosaic_core_tb* dut) {
  ProgImage img;
  mosaic::MemoryModel mem;
  Asm a(kRamBase);

  const uint64_t kOffSlot = kScratch + 0x00;  // RVWMO (ztso=0) target
  const uint64_t kOnSlot  = kScratch + 0x08;  // Ztso  (ztso=1) target
  const uint64_t kRetSlot = kScratch + 0x10;  // back to RVWMO (ztso=0) target

  a.La(T0, "handler");
  a.Csrrw(X0, kCrMtvec, T0);
  // PMP for U-mode execution & RAM
  a.Li32(T0, static_cast<uint32_t>(kPmpAddr0));
  a.Csrrw(X0, kCrPmpaddr0, T0);
  a.Li32(T0, static_cast<uint32_t>(kPmpCfg0));
  a.Csrrw(X0, kCrPmpcfg0, T0);
  a.Li32(S0, static_cast<uint32_t>(kFrame + 0x100));
  a.Li32(S1, static_cast<uint32_t>(kFrame));

  // Reset value must be 0
  a.Csrrs(A1, kCrMcfgZtso, X0);
  a.Sd(A1, S1, 0);

  // Ordinary store + load while ztso_en == 0 (RVWMO -> aq=0, rl=0)
  a.Li32(A0, static_cast<uint32_t>(kOffSlot));
  a.Li64(A2, 0x1111222233334444ull, T6);
  a.Sd(A2, A0, 0);
  a.Ld(A3, A0, 0);
  a.Sd(A3, S1, 8);

  // Enable Ztso with all-ones write -> WARL must canonicalize to 1
  a.Addi(T0, X0, -1);
  a.Csrrw(X0, kCrMcfgZtso, T0);
  a.Csrrs(A1, kCrMcfgZtso, X0);
  a.Sd(A1, S1, 16);

  // Ordinary store + load while ztso_en == 1 (Ztso -> sd has rl=1, ld has aq=1)
  a.Li32(A0, static_cast<uint32_t>(kOnSlot));
  a.Li64(A2, 0x5555666677778888ull, T6);
  a.Sd(A2, A0, 0);
  a.Ld(A3, A0, 0);
  a.Sd(A3, S1, 24);

  // Disable Ztso -> back to 0 (RVWMO)
  a.Csrrw(X0, kCrMcfgZtso, X0);
  a.Csrrs(A1, kCrMcfgZtso, X0);
  a.Sd(A1, S1, 32);

  a.Li32(A0, static_cast<uint32_t>(kRetSlot));
  a.Li64(A2, 0x9999AAAABBBBCCCCull, T6);
  a.Sd(A2, A0, 0);
  a.Ld(A3, A0, 0);
  a.Sd(A3, S1, 40);

  // Drop to U-mode via mret and verify csrr 0x7C1 traps illegal instruction (cause=2)
  a.La(T0, "umode_probe");
  a.Csrrw(X0, kCrMepc, T0);
  a.Csrrw(X0, kCrMstatus, X0);  // MPP = U (00)
  a.Mret();

  a.CodeLabel("umode_probe");
  a.Csrrs(A1, kCrMcfgZtso, X0);  // must trap cause 2 -> handler catches & writes tohost

  // Dedicated trap handler for this scenario: records mcause/mtval and exits tohost
  a.CodeLabel("handler");
  a.Csrrs(T4, kCrMcause, X0);
  a.Csrrs(T5, kCrMtval, X0);
  a.Sd(T4, S0, 0);
  a.Sd(T5, S0, 8);
  EmitToHost(&a);

  a.Resolve();
  a.Finish(&img);

  Harness h(dut, &img, &mem, "ZtsoCSR");
  h.Reset();
  h.RunUntilToHost();

  CheckEq("ztso reset val",     ReadMem64(&mem, kFrame + 0),  0ull);
  CheckEq("ztso=0 ld val",      ReadMem64(&mem, kFrame + 8),  0x1111222233334444ull);
  CheckEq("ztso WARL readback", ReadMem64(&mem, kFrame + 16), 1ull);
  CheckEq("ztso=1 ld val",      ReadMem64(&mem, kFrame + 24), 0x5555666677778888ull);
  CheckEq("ztso cleared val",   ReadMem64(&mem, kFrame + 32), 0ull);
  CheckEq("ztso=0 ret ld val",  ReadMem64(&mem, kFrame + 40), 0x9999AAAABBBBCCCCull);
  CheckEq("ztso U-mode trap",   ReadMem64(&mem, kFrame + 0x100), 2ull);

  int off_wr_rl0 = 0, on_wr_rl1 = 0, on_rd_aq1 = 0, ret_wr_rl0 = 0;
  for (const auto& b : h.beats()) {
    if (b.addr == kOffSlot && b.we && !b.rl) ++off_wr_rl0;
    if (b.addr == kOnSlot  && b.we &&  b.rl) ++on_wr_rl1;
    if (b.addr == kOnSlot  && !b.we && b.aq) ++on_rd_aq1;
    if (b.addr == kRetSlot && b.we && !b.rl) ++ret_wr_rl0;
  }
  CheckEq("RVWMO (ztso=0) store rl=0", off_wr_rl0, 1);
  CheckEq("Ztso  (ztso=1) store rl=1", on_wr_rl1,  1);
  CheckEq("Ztso  (ztso=1) load  aq=1", on_rd_aq1,  1);
  CheckEq("RVWMO restored store rl=0", ret_wr_rl0, 1);
  std::printf("[PASS] Scenario 4: Dynamic Ztso CSR 0x7C1 (reset=0, WARL=1, rl/aq enforcement, U-mode trap)\n");
}

// ============================================================================
// Scenario 5: Smnpm (menvcfg.PMM in S-mode) & Ssnpm (senvcfg.PMM in U-mode)
//             AGU pointer masking on Zacas / Zabha / Zalasr
// ============================================================================
void TestPointerMaskingAtomics(Vmosaic_core_tb* dut) {
  ProgImage img;
  mosaic::MemoryModel mem;
  Asm a(kRamBase);

  const uint64_t kUSlotCas  = kScratch + 0x00;
  const uint64_t kUSlotAmo  = kScratch + 0x08;
  const uint64_t kUSlotLasr = kScratch + 0x10;
  const uint64_t kSSlotCas  = kScratch + 0x18;
  const uint64_t kSSlotAmo  = kScratch + 0x20;
  const uint64_t kSSlotLasr = kScratch + 0x28;
  constexpr uint64_t kTag   = 0xFE00000000000000ull;  // upper 7 tag bits = 0x7F

  WriteMem64(&mem, kUSlotCas, 0x1111222233334444ull);
  WriteMem64(&mem, kUSlotAmo, 0x0000000000000010ull);
  WriteMem64(&mem, kUSlotLasr, 0xCAFE00000000BEEFull);
  WriteMem64(&mem, kSSlotCas, 0x0000000080001234ull);
  WriteMem64(&mem, kSSlotAmo, 0x000000000000ABCDull);
  WriteMem64(&mem, kSSlotLasr, 0x0000000076543210ull);

  // PMP covers 2 MiB RAM for S/U accesses
  a.Li32(T0, static_cast<uint32_t>(kPmpAddr0));
  a.Csrrw(X0, kCrPmpaddr0, T0);
  a.Li32(T0, static_cast<uint32_t>(kPmpCfg0));
  a.Csrrw(X0, kCrPmpcfg0, T0);
  a.Li32(S1, static_cast<uint32_t>(kFrame));

  // ---- Part A: Ssnpm (U-mode via MPRV=1, MPP=U; senvcfg.PMM=10) ----
  a.Li64(T0, kPmm7, T6);
  a.Csrrw(X0, kCrSenvcfg, T0);
  a.Li32(T0, static_cast<uint32_t>(kMstatusMprvU));
  a.Csrrw(X0, kCrMstatus, T0);

  // Tagged amocas.d
  a.Li64(A0, kTag | kUSlotCas, T6);
  a.Li64(A1, 0x1111222233334444ull, T6);
  a.Li64(A2, 0xAAAA5555AAAA5555ull, T6);
  a.Amocas(F3_D, 1, 1, A1, A2, A0);
  a.Sd(A1, S1, 0);

  // Tagged amoadd.b
  a.Li64(A0, kTag | kUSlotAmo, T6);
  a.Li32(A2, 0x05u);
  a.AmoOp(0x00, F3_B, 0, 0, A1, A2, A0);
  a.Sd(A1, S1, 8);

  // Tagged ld.aq + sd.rl
  a.Li64(A0, kTag | kUSlotLasr, T6);
  a.LasrLoad(F3_D, 1, 0, A1, A0);
  a.Sd(A1, S1, 16);
  a.Li64(A2, 0xDEADBEEF12345678ull, T6);
  a.LasrStore(F3_D, 0, 1, A2, A0);

  // ---- Part B: Smnpm (S-mode via MPRV=1, MPP=S; menvcfg.PMM=10, senvcfg.PMM=00) ----
  a.Csrrw(X0, kCrMstatus, X0);
  a.Csrrw(X0, kCrSenvcfg, X0);
  a.Li64(T0, kPmm7, T6);
  a.Csrrw(X0, kCrMenvcfg, T0);
  a.Li32(T0, static_cast<uint32_t>(kMstatusMprvS));
  a.Csrrw(X0, kCrMstatus, T0);

  // Tagged amocas.w
  a.Li64(A0, kTag | kSSlotCas, T6);
  a.Li64(A1, 0x0000000080001234ull, T6);
  a.Li64(A2, 0x0000000013572468ull, T6);
  a.Amocas(F3_W, 1, 0, A1, A2, A0);
  a.Sd(A1, S1, 24);

  // Tagged amoswap.h
  a.Li64(A0, kTag | kSSlotAmo, T6);
  a.Li32(A2, 0x4321u);
  a.AmoOp(0x01, F3_H, 0, 1, A1, A2, A0);
  a.Sd(A1, S1, 32);

  // Tagged lw.aq + sw.rl
  a.Li64(A0, kTag | kSSlotLasr, T6);
  a.LasrLoad(F3_W, 1, 0, A1, A0);
  a.Sd(A1, S1, 40);
  a.Li32(A2, 0xFACEB00Cu);
  a.LasrStore(F3_W, 0, 1, A2, A0);

  a.Csrrw(X0, kCrMstatus, X0);
  EmitToHost(&a);
  a.Finish(&img);

  Harness h(dut, &img, &mem, "SmnpmSsnpmAtomics");
  h.Reset();
  h.RunUntilToHost();

  CheckEq("PM atomics unexpected traps", h.traps().size(), 0);
  // Ssnpm U-mode checks
  CheckEq("Ssnpm amocas.d rd",  ReadMem64(&mem, kFrame + 0),  0x1111222233334444ull);
  CheckEq("Ssnpm amocas.d mem", ReadMem64(&mem, kUSlotCas),   0xAAAA5555AAAA5555ull);
  CheckEq("Ssnpm amoadd.b rd",  ReadMem64(&mem, kFrame + 8),  0x10ull);
  CheckEq("Ssnpm amoadd.b mem", ReadMem64(&mem, kUSlotAmo),   0x15ull);
  CheckEq("Ssnpm ld.aq rd",     ReadMem64(&mem, kFrame + 16), 0xCAFE00000000BEEFull);
  CheckEq("Ssnpm sd.rl mem",    ReadMem64(&mem, kUSlotLasr),  0xDEADBEEF12345678ull);
  // Smnpm S-mode checks
  CheckEq("Smnpm amocas.w rd",  ReadMem64(&mem, kFrame + 24), 0xFFFFFFFF80001234ull);
  CheckEq("Smnpm amocas.w mem", ReadMem64(&mem, kSSlotCas),   0x0000000013572468ull);
  CheckEq("Smnpm amoswap.h rd", ReadMem64(&mem, kFrame + 32), 0xFFFFFFFFFFFFABCDull);
  CheckEq("Smnpm amoswap.h mem", ReadMem64(&mem, kSSlotAmo),  0x0000000000004321ull);
  CheckEq("Smnpm lw.aq rd",     ReadMem64(&mem, kFrame + 40), 0x0000000076543210ull);
  CheckEq("Smnpm sw.rl mem",    ReadMem64(&mem, kSSlotLasr),  0x00000000FACEB00Cull);

  // Confirm ZERO untrimmed tagged addresses ever appeared on the data bus!
  for (const auto& b : h.beats()) {
    if ((b.addr & kTag) != 0) {
      Fail("SmnpmSsnpmAtomics", "unmasked tagged address leaked to bus: " + U64(b.addr));
    }
  }
  std::printf("[PASS] Scenario 5: Smnpm + Ssnpm AGU pointer masking on Zacas/Zabha/Zalasr\n");
}

// ============================================================================
// Scenario 6: Back-to-back Zalasr ordering & bus aq/rl flags under dual-mem
//             dispatch (plain ld + ld.aq, ld.aq + plain ld, sd.aqrl + plain ld,
//             plain sd + sd.rl). Catches mem2 aq/rl drop on DSP_DUAL_MEM tiers!
// ============================================================================
void TestZalasrDualMemOrdering(Vmosaic_core_tb* dut) {
  ProgImage img;
  mosaic::MemoryModel mem;
  Asm a(kRamBase);

  const uint64_t kPlainLd   = kScratch + 0x00;
  const uint64_t kAqLd1     = kScratch + 0x08;
  const uint64_t kAqLd2     = kScratch + 0x10;
  const uint64_t kYngLd1    = kScratch + 0x18;
  const uint64_t kStAqRl    = kScratch + 0x20;
  const uint64_t kAfterStLd = kScratch + 0x28;
  const uint64_t kPlainSt   = kScratch + 0x30;
  const uint64_t kStRl      = kScratch + 0x38;

  WriteMem64(&mem, kPlainLd,   0x1111222233334444ull);
  WriteMem64(&mem, kAqLd1,     0x8888777766665555ull);
  WriteMem64(&mem, kAqLd2,     0x9999AAAABBBBCCCCull);
  WriteMem64(&mem, kYngLd1,    0x123456789ABCDEF0ull);
  WriteMem64(&mem, kStAqRl,    0x0000000000000000ull);
  WriteMem64(&mem, kAfterStLd, 0xFEEDFACECAFEBEEFull);
  WriteMem64(&mem, kPlainSt,   0x0000000000000000ull);
  WriteMem64(&mem, kStRl,      0x0000000000000000ull);

  a.Li32(S1, static_cast<uint32_t>(kFrame));

  // 6a. Back-to-back plain `ld` immediately followed by `ld.aq` (both bases ready!)
  a.Li32(A0, static_cast<uint32_t>(kPlainLd));
  a.Li32(A1, static_cast<uint32_t>(kAqLd1));
  a.Emit(0x0330000Fu);  // fence rw, rw (ensure A0/A1 ready before pair)
  a.Ld(A2, A0, 0);
  a.LasrLoad(F3_D, 1, 0, A3, A1);  // ld.aq a3, (a1)
  a.Sd(A2, S1, 0);
  a.Sd(A3, S1, 8);

  // 6b. Back-to-back `ld.aq` immediately followed by younger plain `ld`
  a.Li32(A0, static_cast<uint32_t>(kAqLd2));
  a.Li32(A1, static_cast<uint32_t>(kYngLd1));
  a.Emit(0x0330000Fu);
  a.LasrLoad(F3_D, 1, 0, A2, A0);  // ld.aq a2, (a0)
  a.Ld(A3, A1, 0);                 // younger plain ld must NOT overtake ld.aq
  a.Sd(A2, S1, 16);
  a.Sd(A3, S1, 24);

  // 6c. Back-to-back `sd.aqrl` immediately followed by younger plain `ld` (diff + same addr)
  a.Li32(A0, static_cast<uint32_t>(kStAqRl));
  a.Li32(A1, static_cast<uint32_t>(kAfterStLd));
  a.Li64(T0, 0xDEAD1234BEEF5678ull, T6);
  a.Emit(0x0330000Fu);
  a.LasrStore(F3_D, 1, 1, T0, A0);  // sd.aqrl t0, (a0)
  a.Ld(A2, A1, 0);                  // younger plain ld (diff addr) must issue AFTER sd.aqrl
  a.Ld(A3, A0, 0);                  // younger plain ld (same addr) sees stored value
  a.Sd(A2, S1, 32);
  a.Sd(A3, S1, 40);

  // 6d. Back-to-back plain `sd` immediately followed by `sd.rl`
  a.Li32(A0, static_cast<uint32_t>(kPlainSt));
  a.Li32(A1, static_cast<uint32_t>(kStRl));
  a.Li64(T0, 0x0102030405060708ull, T6);
  a.Li64(T1, 0xF1F2F3F4F5F6F7F8ull, T6);
  a.Emit(0x0330000Fu);
  a.Sd(T0, A0, 0);
  a.LasrStore(F3_D, 0, 1, T1, A1);  // sd.rl t1, (a1)

  EmitToHost(&a);
  a.Finish(&img);

  Harness h(dut, &img, &mem, "ZalasrDualMem");
  h.Reset();
  h.RunUntilToHost();

  CheckEq("6: unexpected traps",  h.traps().size(), 0);
  CheckEq("6a plain ld val",      ReadMem64(&mem, kFrame + 0),  0x1111222233334444ull);
  CheckEq("6a ld.aq val",         ReadMem64(&mem, kFrame + 8),  0x8888777766665555ull);
  CheckEq("6b ld.aq val",         ReadMem64(&mem, kFrame + 16), 0x9999AAAABBBBCCCCull);
  CheckEq("6b yng ld val",        ReadMem64(&mem, kFrame + 24), 0x123456789ABCDEF0ull);
  CheckEq("6c after-st ld val",   ReadMem64(&mem, kFrame + 32), 0xFEEDFACECAFEBEEFull);
  CheckEq("6c same-addr ld val",  ReadMem64(&mem, kFrame + 40), 0xDEAD1234BEEF5678ull);
  CheckEq("6c sd.aqrl mem",       ReadMem64(&mem, kStAqRl),     0xDEAD1234BEEF5678ull);
  CheckEq("6d plain sd mem",      ReadMem64(&mem, kPlainSt),    0x0102030405060708ull);
  CheckEq("6d sd.rl mem",         ReadMem64(&mem, kStRl),       0xF1F2F3F4F5F6F7F8ull);

  bool saw_aq1 = false, saw_aq2 = false, saw_yng1 = false;
  bool saw_st_aqrl = false, saw_after_st = false, saw_st_rl = false;
  uint64_t cyc_aq2 = 0, cyc_yng1 = 0, cyc_st_aqrl = 0, cyc_after_st = 0;

  for (const auto& b : h.beats()) {
    if (!b.we && b.addr == kAqLd1) {
      if (!b.aq) Fail("ZalasrDualMem", "6a: ld.aq after plain ld dropped aq=1 on data bus!");
      saw_aq1 = true;
    }
    if (!b.we && b.addr == kAqLd2) {
      if (!b.aq) Fail("ZalasrDualMem", "6b: ld.aq before plain ld dropped aq=1 on data bus!");
      saw_aq2 = true;
      cyc_aq2 = b.cycle;
    }
    if (!b.we && b.addr == kYngLd1) {
      saw_yng1 = true;
      cyc_yng1 = b.cycle;
    }
    if (b.we && b.addr == kStAqRl) {
      if (!b.aq || !b.rl) {
        Fail("ZalasrDualMem", "6c: sd.aqrl dropped aq/rl flags on data bus!");
      }
      saw_st_aqrl = true;
      cyc_st_aqrl = b.cycle;
    }
    if (!b.we && b.addr == kAfterStLd) {
      saw_after_st = true;
      cyc_after_st = b.cycle;
    }
    if (b.we && b.addr == kStRl) {
      if (!b.rl) Fail("ZalasrDualMem", "6d: sd.rl after plain sd dropped rl=1 on data bus!");
      saw_st_rl = true;
    }
  }

  CheckEq("6a saw ld.aq beat",      saw_aq1 ? 1 : 0, 1);
  CheckEq("6b saw ld.aq beat",      saw_aq2 ? 1 : 0, 1);
  CheckEq("6b saw yng ld beat",     saw_yng1 ? 1 : 0, 1);
  CheckEq("6c saw sd.aqrl beat",    saw_st_aqrl ? 1 : 0, 1);
  CheckEq("6c saw after-st ld",     saw_after_st ? 1 : 0, 1);
  CheckEq("6d saw sd.rl beat",      saw_st_rl ? 1 : 0, 1);

  if (cyc_yng1 <= cyc_aq2) {
    Fail("ZalasrDualMem", "6b: younger plain ld overtook ld.aq (ld cycle=" +
                              Dec(cyc_yng1) + " <= ld.aq cycle=" + Dec(cyc_aq2) + ")");
  }
  if (cyc_after_st <= cyc_st_aqrl) {
    Fail("ZalasrDualMem", "6c: younger plain ld overtook sd.aqrl (ld cycle=" +
                              Dec(cyc_after_st) + " <= sd.aqrl cycle=" + Dec(cyc_st_aqrl) + ")");
  }
  std::printf("[PASS] Scenario 6: Zalasr back-to-back dual-mem ordering (aq/rl bus flags & strict acquire/release order)\n");
}

// ============================================================================
// Scenario 7: Wave 14C-2 RV64 Zacas 128-bit amocas.q (funct3=3'b100, Zama16b)
//   - 128b compare-hit: atomic 16B swap, returns {old_lo, old_hi} in (rd, rd+1)
//   - 128b compare-miss (lo differs & lo-match/hi-differs): ZERO write beats
//     (zero partial store leak!), returns {old_lo, old_hi} in (rd, rd+1)
//   - rd == x0: compares vs 128'd0, leaves BOTH x0 and x1 completely untouched
//   - rs2 == x0: swaps in 128'd0
//   - odd rd / odd rs2: traps Illegal Instruction (cause=2), zero bus beats
//   - 16B-misaligned (+4, +8): traps Store/AMO Address Misaligned (cause=6),
//     zero bus beats
//   - PMP deny: traps Store/AMO Access Fault (cause=7), zero bus beats
// ============================================================================
void TestAmocasQ128(Vmosaic_core_tb* dut) {
  ProgImage img;
  mosaic::MemoryModel mem;
  Asm a(kRamBase);

  // All 16B-aligned scratch slots (kScratch = 0x80003000)
  const uint64_t kSlotHit    = kScratch + 0x00;  // 16B hit
  const uint64_t kSlotMissLo = kScratch + 0x10;  // 16B miss on low dword
  const uint64_t kSlotMissHi = kScratch + 0x20;  // 16B miss on high dword (lo matches!)
  const uint64_t kSlotRdX0   = kScratch + 0x30;  // rd == x0 (hit then miss)
  const uint64_t kSlotRs2X0  = kScratch + 0x40;  // rs2 == x0 (swap in 128'd0)

  WriteMem64(&mem, kSlotHit + 0,    0x1122334455667788ull);
  WriteMem64(&mem, kSlotHit + 8,    0x99AABBCCDDEEFF00ull);
  WriteMem64(&mem, kSlotMissLo + 0, 0xCAFEBABE00001111ull);
  WriteMem64(&mem, kSlotMissLo + 8, 0xDEADFACE22223333ull);
  WriteMem64(&mem, kSlotMissHi + 0, 0x0123456789ABCDEFull);
  WriteMem64(&mem, kSlotMissHi + 8, 0xFEDCBA9876543210ull);
  WriteMem64(&mem, kSlotRdX0 + 0,   0x0000000000000000ull);
  WriteMem64(&mem, kSlotRdX0 + 8,   0x0000000000000000ull);
  WriteMem64(&mem, kSlotRs2X0 + 0,  0xAAAAAAAAAAAAAAAAull);
  WriteMem64(&mem, kSlotRs2X0 + 8,  0x5555555555555555ull);

  a.La(T0, "handler");
  a.Csrrw(X0, kCrMtvec, T0);
  // PMP entry 0 covers 2 MiB RAM for MPRV U-mode deny test
  a.Li32(T0, static_cast<uint32_t>(kPmpAddr0));
  a.Csrrw(X0, kCrPmpaddr0, T0);
  a.Li32(T0, static_cast<uint32_t>(kPmpCfg0));
  a.Csrrw(X0, kCrPmpcfg0, T0);

  a.Li32(S0, static_cast<uint32_t>(kFrame + 0x100));  // trap log pointer
  a.Li32(S1, static_cast<uint32_t>(kFrame));          // result frame

  // 7a. amocas.q HIT: (A2,A3) matches mem, swaps in (A4,A5), returns old in (A2,A3)
  a.Li32(A0, static_cast<uint32_t>(kSlotHit));
  a.Li64(A2, 0x1122334455667788ull, T6);
  a.Li64(A3, 0x99AABBCCDDEEFF00ull, T6);
  a.Li64(A4, 0xF0E1D2C3B4A59687ull, T6);
  a.Li64(A5, 0x78695A4B3C2D1E0Full, T6);
  a.Amocas(F3_Q, 1, 1, A2, A4, A0);  // amocas.q.aqrl a2, a4, (a0)
  a.Sd(A2, S1, 0);
  a.Sd(A3, S1, 8);

  // 7b. amocas.q MISS (low dword differs): ZERO store beats, returns old pair
  a.Li32(A0, static_cast<uint32_t>(kSlotMissLo));
  a.Li64(A2, 0xCAFEBABE00001112ull, T6);  // lo differs by 1
  a.Li64(A3, 0xDEADFACE22223333ull, T6);  // hi matches
  a.Li64(A4, 0x1111111111111111ull, T6);
  a.Li64(A5, 0x2222222222222222ull, T6);
  a.Amocas(F3_Q, 1, 0, A2, A4, A0);
  a.Sd(A2, S1, 16);
  a.Sd(A3, S1, 24);

  // 7c. amocas.q MISS (low dword MATCHES, high dword differs): ZERO partial store leak!
  a.Li32(A0, static_cast<uint32_t>(kSlotMissHi));
  a.Li64(A2, 0x0123456789ABCDEFull, T6);  // lo matches!
  a.Li64(A3, 0xFEDCBA9876543211ull, T6);  // hi differs by 1!
  a.Li64(A4, 0x3333333333333333ull, T6);
  a.Li64(A5, 0x4444444444444444ull, T6);
  a.Amocas(F3_Q, 0, 1, A2, A4, A0);
  a.Sd(A2, S1, 32);
  a.Sd(A3, S1, 40);

  // 7d. amocas.q rd == x0: HIT on {0,0} then MISS on non-zero; x0==0 & x1 untouched!
  a.Li64(X1, 0xA1B2C3D4E5F60718ull, T6);
  a.Li32(A0, static_cast<uint32_t>(kSlotRdX0));
  a.Li64(A4, 0x13579BDF2468ACE0ull, T6);
  a.Li64(A5, 0x0ECA8642FDB97531ull, T6);
  a.Amocas(F3_Q, 1, 1, X0, A4, A0);       // HIT (mem=={0,0}) -> writes {A4,A5}
  a.Li64(A4, 0xFFFFFFFFFFFFFFFFull, T6);
  a.Li64(A5, 0xFFFFFFFFFFFFFFFFull, T6);
  a.Amocas(F3_Q, 0, 0, X0, A4, A0);       // MISS (mem!={0,0}) -> unchanged, 0 writes
  a.Addi(T0, X0, 0);
  a.Sd(T0, S1, 48);                       // x0 must remain 0
  a.Sd(X1, S1, 56);                       // x1 must remain 0xA1B2C3D4E5F60718

  // 7e. amocas.q rs2 == x0: HIT swaps in 128'd0, returns old pair in (A2,A3)
  a.Li32(A0, static_cast<uint32_t>(kSlotRs2X0));
  a.Li64(A2, 0xAAAAAAAAAAAAAAAAull, T6);
  a.Li64(A3, 0x5555555555555555ull, T6);
  a.Amocas(F3_Q, 1, 1, A2, X0, A0);
  a.Sd(A2, S1, 64);
  a.Sd(A3, S1, 72);

  // 7f. Odd rd (A1 = x11) & odd rs2 (A5 = x15) -> Illegal Instruction (cause=2)
  a.Li32(A0, static_cast<uint32_t>(kSlotHit));
  a.Amocas(F3_Q, 0, 0, A1, A4, A0);       // trap #0: mcause=2 (odd rd)
  a.Amocas(F3_Q, 0, 0, A2, A5, A0);       // trap #1: mcause=2 (odd rs2)

  // 7g. 16B-misaligned addresses (+4 and +8) -> Store/AMO Misaligned (cause=6)
  a.Li32(A0, static_cast<uint32_t>(kSlotHit + 4));
  a.Amocas(F3_Q, 0, 0, A2, A4, A0);       // trap #2: mcause=6, mtval=kSlotHit+4
  a.Li32(A0, static_cast<uint32_t>(kSlotHit + 8));
  a.Amocas(F3_Q, 0, 0, A2, A4, A0);       // trap #3: mcause=6, mtval=kSlotHit+8

  // 7h. PMP deny on 16B-aligned amocas.q (MPRV=1, MPP=U, 0x90000000 outside RAM)
  a.Li32(T0, static_cast<uint32_t>(kMstatusMprvU));
  a.Csrrw(X0, kCrMstatus, T0);
  a.Li32(A0, 0x90000000u);
  a.Amocas(F3_Q, 0, 0, A2, A4, A0);       // trap #4: mcause=7, mtval=0x90000000
  a.Csrrw(X0, kCrMstatus, X0);

  EmitToHost(&a);
  EmitSkipTrapHandler(&a);
  a.Resolve();
  a.Finish(&img);

  Harness h(dut, &img, &mem, "AmocasQ128");
  h.Reset();
  h.RunUntilToHost();

  // Verify returned 128-bit register pairs
  CheckEq("7a hit old_lo",    ReadMem64(&mem, kFrame + 0),  0x1122334455667788ull);
  CheckEq("7a hit old_hi",    ReadMem64(&mem, kFrame + 8),  0x99AABBCCDDEEFF00ull);
  CheckEq("7b miss_lo old_lo", ReadMem64(&mem, kFrame + 16), 0xCAFEBABE00001111ull);
  CheckEq("7b miss_lo old_hi", ReadMem64(&mem, kFrame + 24), 0xDEADFACE22223333ull);
  CheckEq("7c miss_hi old_lo", ReadMem64(&mem, kFrame + 32), 0x0123456789ABCDEFull);
  CheckEq("7c miss_hi old_hi", ReadMem64(&mem, kFrame + 40), 0xFEDCBA9876543210ull);
  CheckEq("7d rd=x0 x0==0",   ReadMem64(&mem, kFrame + 48), 0ull);
  CheckEq("7d rd=x0 x1 intact", ReadMem64(&mem, kFrame + 56), 0xA1B2C3D4E5F60718ull);
  CheckEq("7e rs2=x0 old_lo", ReadMem64(&mem, kFrame + 64), 0xAAAAAAAAAAAAAAAAull);
  CheckEq("7e rs2=x0 old_hi", ReadMem64(&mem, kFrame + 72), 0x5555555555555555ull);

  // Verify 128-bit memory contents
  CheckEq("7a hit mem_lo",    ReadMem64(&mem, kSlotHit + 0),    0xF0E1D2C3B4A59687ull);
  CheckEq("7a hit mem_hi",    ReadMem64(&mem, kSlotHit + 8),    0x78695A4B3C2D1E0Full);
  CheckEq("7b miss_lo mem_lo", ReadMem64(&mem, kSlotMissLo + 0), 0xCAFEBABE00001111ull);
  CheckEq("7b miss_lo mem_hi", ReadMem64(&mem, kSlotMissLo + 8), 0xDEADFACE22223333ull);
  CheckEq("7c miss_hi mem_lo", ReadMem64(&mem, kSlotMissHi + 0), 0x0123456789ABCDEFull);
  CheckEq("7c miss_hi mem_hi", ReadMem64(&mem, kSlotMissHi + 8), 0xFEDCBA9876543210ull);
  CheckEq("7d rd=x0 mem_lo",  ReadMem64(&mem, kSlotRdX0 + 0),   0x13579BDF2468ACE0ull);
  CheckEq("7d rd=x0 mem_hi",  ReadMem64(&mem, kSlotRdX0 + 8),   0x0ECA8642FDB97531ull);
  CheckEq("7e rs2=x0 mem_lo", ReadMem64(&mem, kSlotRs2X0 + 0),  0ull);
  CheckEq("7e rs2=x0 mem_hi", ReadMem64(&mem, kSlotRs2X0 + 8),  0ull);

  // Verify exact bus beats: ZERO write beats on misses, ZERO beats on faults
  int hit_rd = 0, hit_wr = 0;
  int miss_lo_rd = 0, miss_lo_wr = 0;
  int miss_hi_rd = 0, miss_hi_wr = 0;
  int rdx0_rd = 0, rdx0_wr = 0;
  int rs2x0_wr = 0;
  int fault_beats = 0;
  for (const auto& b : h.beats()) {
    if (b.addr == kSlotHit || b.addr == kSlotHit + 8) {
      if (b.amo && b.amo_op == 9) {
        if (b.we) ++hit_wr;
        else ++hit_rd;
      }
    }
    if (b.addr == kSlotMissLo || b.addr == kSlotMissLo + 8) {
      if (b.we) ++miss_lo_wr;
      else ++miss_lo_rd;
    }
    if (b.addr == kSlotMissHi || b.addr == kSlotMissHi + 8) {
      if (b.we) ++miss_hi_wr;
      else ++miss_hi_rd;
    }
    if (b.addr == kSlotRdX0 || b.addr == kSlotRdX0 + 8) {
      if (b.we) ++rdx0_wr;
      else ++rdx0_rd;
    }
    if (b.addr == kSlotRs2X0 || b.addr == kSlotRs2X0 + 8) {
      if (b.we) ++rs2x0_wr;
    }
    if (b.addr == kSlotHit + 4 || b.addr == 0x90000000ull || b.addr == 0x90000008ull) {
      ++fault_beats;
    }
  }
  CheckEq("7a hit read beats",  hit_rd, 2);
  CheckEq("7a hit write beats", hit_wr, 2);
  CheckEq("7b miss_lo read beats",  miss_lo_rd, 2);
  CheckEq("7b miss_lo write beats (ZERO leak)", miss_lo_wr, 0);
  CheckEq("7c miss_hi read beats",  miss_hi_rd, 2);
  CheckEq("7c miss_hi write beats (ZERO partial store leak)", miss_hi_wr, 0);
  CheckEq("7d rd=x0 total read beats (hit+miss)",  rdx0_rd, 4);
  CheckEq("7d rd=x0 total write beats (hit only)", rdx0_wr, 2);
  CheckEq("7e rs2=x0 write beats", rs2x0_wr, 2);
  CheckEq("7f-7h fault bus beats", fault_beats, 0);

  // Verify 5 expected traps
  CheckEq("7f-7h trap count", h.traps().size(), 5);
  CheckEq("trap0 cause (odd rd illegal)",  ReadMem64(&mem, kFrame + 0x100), 2);
  CheckEq("trap1 cause (odd rs2 illegal)", ReadMem64(&mem, kFrame + 0x110), 2);
  CheckEq("trap2 cause (misalign +4)",     ReadMem64(&mem, kFrame + 0x120), 6);
  CheckEq("trap2 tval  (misalign +4)",     ReadMem64(&mem, kFrame + 0x128), kSlotHit + 4);
  CheckEq("trap3 cause (misalign +8)",     ReadMem64(&mem, kFrame + 0x130), 6);
  CheckEq("trap3 tval  (misalign +8)",     ReadMem64(&mem, kFrame + 0x138), kSlotHit + 8);
  CheckEq("trap4 cause (PMP deny)",        ReadMem64(&mem, kFrame + 0x140), 7);
  CheckEq("trap4 tval  (PMP deny)",        ReadMem64(&mem, kFrame + 0x148), 0x90000000ull);

  std::printf("[PASS] Scenario 7: Zacas 128-bit amocas.q (hit/miss/zero-partial-leak/rd=x0/rs2=x0/odd-reg-illegal/16B-misalign/PMP)\n");
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  bool use_reporter = false;
  for (int i = 1; i < argc; i++) {
    if (std::string(argv[i]) == "--case") {
      use_reporter = true;
      break;
    }
  }
  Vmosaic_core_tb dut;
  if (!use_reporter) {
    try {
      TestZacas(&dut);
      TestZabha(&dut);
      TestZalasr(&dut);
      TestZtsoCsr(&dut);
      TestPointerMaskingAtomics(&dut);
      TestZalasrDualMemOrdering(&dut);
      TestAmocasQ128(&dut);
    } catch (const Failure& f) {
      std::fprintf(stderr, "[FAIL] %s\n", f.what.c_str());
      dut.final();
      return 1;
    }
    std::printf("ALL WAVE 13B-5 E2E SCENARIOS PASSED!\n");
    dut.final();
    return 0;
  }

  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  bool passed = true;
  std::string detail;
  try {
    TestZacas(&dut);
    reporter.Check(true, "Scenario 1: Zacas amocas.{b,h,w,d}");
    TestZabha(&dut);
    reporter.Check(true, "Scenario 2: Zabha 9 ops x {.b,.h}");
    TestZalasr(&dut);
    reporter.Check(true, "Scenario 3: Zalasr l*.aq & s*.rl");
    TestZtsoCsr(&dut);
    reporter.Check(true, "Scenario 4: Dynamic Ztso CSR 0x7C1");
    TestPointerMaskingAtomics(&dut);
    reporter.Check(true, "Scenario 5: Smnpm + Ssnpm AGU pointer masking");
    TestZalasrDualMemOrdering(&dut);
    reporter.Check(true, "Scenario 6: Zalasr back-to-back dual-mem ordering");
    TestAmocasQ128(&dut);
    reporter.Check(true, "Scenario 7: Zacas 128-bit amocas.q (Zama16b)");
    detail = "scenarios=7 checks=" + Dec(reporter.checks()) +
             " seed=" + Dec(options.seed);
  } catch (const Failure& f) {
    reporter.Mismatch(f.what, "Wave 13B-5 Zacas/Zabha/Zalasr/Ztso contract holds",
                      "contract violated");
    passed = false;
    detail = "contract violated: " + f.what;
  }
  dut.final();
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
