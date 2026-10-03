// ============================================================================
// tb_core_zicclsm.cpp -- CASE=core.zicclsm_misaligned (profile p1).
//
// The endpoint case `lsu.misaligned_access` proves the misaligned split at the
// memory boundary. This case proves the *core* half: that a misaligned load and
// a misaligned store to cacheable main memory (RVA23U64 Zicclsm) actually
// retire and produce the right memory, end to end through dispatch -> store
// queue / load queue -> mosaic_lsu_endpoint -> L1 cache path -> memory.
//
// The program is hand-assembled so the case owns every byte and no external ELF
// stands between the claim and what the machine is fed. It performs:
//
//   sd   at a 8-aligned RAM word        (an aligned store, the baseline)
//   lw   at +3 (within one 8B window)   (a supported misaligned load)
//   sw   at +3 (within one 8B window)   (a supported misaligned store)
//   sw   at +5 (crosses the 8B window)  (the block/window-boundary split)
//   lw   at +5 (crosses the 8B window)  (the block/window-boundary split)
//   lh   at +7 (crosses the 8B window)
//
// and writes its three result words back to RAM. The expected values are
// derived below from the instruction semantics, byte by byte, not from the DUT.
//
// It runs with the data cache **on** and **off**; the memory result and the
// retirement must be identical, and no trap may fire -- the machine that was
// asked to support these accesses must not raise cause 4 or 6.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <deque>
#include <string>
#include <vector>

#include "Vmosaic_core_tb.h"
#include "memory_model.h"
#include "sim_common.h"
#include "bus_reset_gate.h"

namespace {

using mosaic::AccessStatus;
using mosaic::MemoryModel;

constexpr uint64_t kRamBase = 0x80000000ull;
constexpr uint64_t kScratch = 0x80002000ull;   // the program's data area
constexpr uint64_t kToHost  = 0x80001000ull;
constexpr int kResetCycles = 8;
constexpr int kMaxRunCycles = 400000;
constexpr int kDrainCycles = 512;

// --------------------------------------------------------------- the assembler
uint32_t EncI(int imm, int rs1, int f3, int rd, int op) {
  return (uint32_t(imm & 0xfff) << 20) | (uint32_t(rs1) << 15) |
         (uint32_t(f3) << 12) | (uint32_t(rd) << 7) | uint32_t(op);
}
uint32_t EncS(int imm, int rs2, int rs1, int f3, int op) {
  return (uint32_t((imm >> 5) & 0x7f) << 25) | (uint32_t(rs2) << 20) |
         (uint32_t(rs1) << 15) | (uint32_t(f3) << 12) |
         (uint32_t(imm & 0x1f) << 7) | uint32_t(op);
}
uint32_t EncR(int f7, int rs2, int rs1, int f3, int rd, int op) {
  return (uint32_t(f7 & 0x7f) << 25) | (uint32_t(rs2) << 20) |
         (uint32_t(rs1) << 15) | (uint32_t(f3) << 12) | (uint32_t(rd) << 7) |
         uint32_t(op);
}
uint32_t EncU(int imm20, int rd, int op) {
  return (uint32_t(imm20) << 12) | (uint32_t(rd) << 7) | uint32_t(op);
}
uint32_t EncJ(int imm, int rd, int op) {
  return (uint32_t((imm >> 20) & 1) << 31) | (uint32_t((imm >> 1) & 0x3ff) << 21) |
         (uint32_t((imm >> 11) & 1) << 20) | (uint32_t((imm >> 12) & 0xff) << 12) |
         (uint32_t(rd) << 7) | uint32_t(op);
}
constexpr int kOpLui = 0x37, kOpJal = 0x6f, kOpLoad = 0x03, kOpStore = 0x23,
              kOpImm = 0x13, kOpReg = 0x33;
constexpr int kF3Sd = 3, kF3Sw = 2, kF3Ld = 3, kF3Lw = 2, kF3Lh = 1, kF3Addi = 0,
              kF3Slli = 1, kF3Srli = 5, kF3Or = 6;

class Asm {
 public:
  void Lui(int rd, int imm20) { Emit(EncU(imm20, rd, kOpLui)); }
  void Addi(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, kF3Addi, rd, kOpImm)); }
  void Slli(int rd, int rs1, int sh) { Emit(EncI(sh, rs1, kF3Slli, rd, kOpImm)); }
  void Srli(int rd, int rs1, int sh) { Emit(EncI(sh, rs1, kF3Srli, rd, kOpImm)); }
  void Or(int rd, int rs1, int rs2) { Emit(EncR(0, rs2, rs1, kF3Or, rd, kOpReg)); }
  void Ld(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, kF3Ld, rd, kOpLoad)); }
  void Lw(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, kF3Lw, rd, kOpLoad)); }
  void Lh(int rd, int rs1, int imm) { Emit(EncI(imm, rs1, kF3Lh, rd, kOpLoad)); }
  void Sd(int rs2, int rs1, int imm) { Emit(EncS(imm, rs2, rs1, kF3Sd, kOpStore)); }
  void Sw(int rs2, int rs1, int imm) { Emit(EncS(imm, rs2, rs1, kF3Sw, kOpStore)); }
  void FenceI() { Emit(0x0000100fu); }
  void Park() { Emit(EncJ(0, 0, kOpJal)); }
  // The front end fetches ahead of the park loop; unfilled memory reads as zero
  // and a zero word is a compressed illegal instruction that stops the core. Pad
  // with `addi x0,x0,0` so every byte the front end can reach is a valid word.
  void PadTo(size_t bytes) {
    while (code_.size() * 4 < bytes) Emit(0x00000013u);
  }
  std::vector<uint8_t> Bytes() const {
    std::vector<uint8_t> out;
    out.reserve(code_.size() * 4);
    for (uint32_t w : code_) {
      for (int b = 0; b < 4; b++) out.push_back(uint8_t((w >> (8 * b)) & 0xff));
    }
    return out;
  }
  size_t size() const { return code_.size() * 4; }

 private:
  void Emit(uint32_t w) { code_.push_back(w); }
  std::vector<uint32_t> code_;
};

std::vector<uint8_t> BuildProgram() {
  Asm a;
  const int zero = 0, t0 = 5, t1 = 6, t2 = 7, t3 = 28, t4 = 29, t5 = 30, t6 = 31;
  const int s0 = 8;
  a.Lui(s0, 0x80002);             // s0 = 0x80002000 (scratch; LUI sign-extends,
  a.Slli(s0, s0, 32);             //   so zero-extend the low 32 bits)
  a.Srli(s0, s0, 32);
  // t0 = 0x1122334455667788
  a.Lui(t0, 0x11223);
  a.Addi(t0, t0, 0x344);
  a.Slli(t0, t0, 32);
  a.Lui(t1, 0x55667);
  a.Addi(t1, t1, 0x788);
  a.Or(t0, t0, t1);
  a.Sd(t0, s0, 0);
  // the misaligned accesses
  a.Lw(t2, s0, 3);                // 0x22334455
  a.Addi(t3, t2, 1);              // 0x22334456
  a.Sw(t3, s0, 3);                // within-window misaligned store
  a.Addi(t4, t3, 0x100);          // 0x22334556
  a.Sw(t4, s0, 5);                // window-crossing misaligned store
  a.Lw(t5, s0, 5);                // window-crossing misaligned load
  a.Lh(t6, s0, 7);                // window-crossing misaligned half
  a.Sd(t2, s0, 0x20);
  a.Sd(t5, s0, 0x28);
  a.Sd(t6, s0, 0x30);
  // exit: write TOHOST = 1
  a.Lui(t0, 0x80001);             // 0x80001000 (zero-extended)
  a.Slli(t0, t0, 32);
  a.Srli(t0, t0, 32);
  a.Addi(t1, zero, 1);
  a.Sw(t1, t0, 0);
  // The exit word and the results are cacheable; FENCE.I flushes the data cache
  // so their write-back reaches the harness's memory model (cache-path's rule).
  a.FenceI();
  a.Park();
  a.PadTo(0x100);
  return a.Bytes();
}

// --------------------------------------------------------------- the bus
struct Rsp {
  uint64_t rdata = 0;
  bool fault = false;
  uint32_t id = 0;
  uint32_t epoch = 0;
};

class Bus {
 public:
  struct Req {
    bool we = false;
    uint64_t addr = 0;
    unsigned size = 0;
    uint64_t wdata = 0;
    uint8_t wstrb = 0;
    uint32_t id = 0;
    uint32_t epoch = 0;
    bool inst = false;
  };
  explicit Bus(MemoryModel* mem, int latency = 1)
      : mem_(mem), latency_(latency < 0 ? 0 : latency) {}
  void Reset() { inflight_.clear(); ready_.clear(); }
  bool HasRsp() const { return !ready_.empty(); }
  const Rsp& Current() const { return ready_.front(); }
  void Accept(const Req& r) {
    Rsp resp = Perform(r);
    resp.id = r.id;
    resp.epoch = r.epoch;
    inflight_.push_back({resp, latency_});
  }
  void Pop() { ready_.pop_front(); }
  void Advance() {
    for (size_t i = 0; i < inflight_.size();) {
      if (--inflight_[i].left <= 0) {
        ready_.push_back(inflight_[i].rsp);
        inflight_.erase(inflight_.begin() + long(i));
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
  uint64_t ReadWindow(uint64_t base, bool* ok) {
    uint64_t v = 0;
    for (unsigned i = 0; i < 8; i++) {
      uint64_t byte = 0;
      if (mem_->Read(base + i, 1, &byte) != AccessStatus::kOk) {
        *ok = false;
        return 0;
      }
      v |= (byte & 0xffull) << (8 * i);
    }
    return v;
  }
  Rsp Perform(const Req& r) {
    Rsp resp;
    if (r.inst) {
      const unsigned n = 1u << r.size;
      uint64_t v = 0;
      for (unsigned i = 0; i < n; i++) {
        uint64_t byte = 0;
        if (mem_->Read(r.addr + i, 1, &byte) != AccessStatus::kOk) {
          resp.fault = true;
          return resp;
        }
        v |= (byte & 0xffull) << (8 * i);
      }
      resp.rdata = v;
      return resp;
    }
    const uint64_t base = r.addr & ~7ull;
    bool ok = true;
    if (r.we) {
      uint64_t window = ReadWindow(base, &ok);
      if (!ok) {
        resp.fault = true;
        return resp;
      }
      for (unsigned i = 0; i < 8; i++) {
        if (((r.wstrb >> i) & 1u) != 0u) {
          window = (window & ~(0xffull << (8 * i))) |
                   (((r.wdata >> (8 * i)) & 0xffull) << (8 * i));
        }
      }
      resp.fault = mem_->Write(base, 8, window) != AccessStatus::kOk;
    } else {
      resp.rdata = ReadWindow(base, &ok);
      if (!ok) resp.fault = true;
    }
    return resp;
  }
  MemoryModel* mem_;
  int latency_;
  std::deque<Entry> inflight_;
  std::deque<Rsp> ready_;
};

struct RunRec {
  bool finished = false;
  bool passed = false;
  uint64_t exit_code = 0;
  uint64_t traps = 0;
  uint64_t first_trap_cause = 0;
  uint64_t misaligned = 0;
  uint64_t dmem_beats = 0;
  uint64_t mem_scratch = 0;       // the doubleword at kScratch
  uint8_t mem_scratch_p8 = 0;     // byte kScratch+8 (written by the crossing sw)
  uint64_t result0 = 0, result1 = 0, result2 = 0;
  uint64_t stopped = 0, illegal = 0, unsupported = 0, head_pc = 0, redirect = 0, commit = 0;
  uint64_t deliver_pc = 0, deliver_bits = 0, deliver_valid = 0, trap_epc = 0, trap_cause = 0, trap_tval = 0;
  uint64_t first_trap_cycle = 0, redir_pc = 0, head_valid = 0;
};

class CoreRun {
 public:
  explicit CoreRun(Vmosaic_core_tb* dut) : dut_(dut) {}

  RunRec Run(bool cache_en) {
    MemoryModel mem;
    std::vector<uint8_t> image = BuildProgram();
    mosaic::Image img;
    mosaic::Segment seg;
    seg.vaddr = kRamBase;
    seg.memsz = 0x4000;
    seg.filesz = image.size();
    seg.flags = 7;
    seg.data = image;
    img.segments.push_back(seg);
    img.entry = kRamBase;
    std::string detail;
    if (!mem.LoadImage(img, &detail)) {
      throw std::string("program load failed: ") + detail;
    }

    Bus imem(&mem, 1);
    Bus dmem(&mem, 1);
    imem.Reset();
    dmem.Reset();

    for (int i = 0; i < kResetCycles; i++) Cycle(&imem, &dmem, cache_en, true);
    RunRec rec;
    for (int i = 0; i < kMaxRunCycles; i++) {
      Cycle(&imem, &dmem, cache_en, false);
      if (dut_->o_trap_valid_o != 0) {
        if (rec.traps == 0) {
          rec.first_trap_cause = dut_->o_trap_cause_o;
          rec.trap_epc = dut_->o_trap_epc_o;
          rec.trap_tval = dut_->o_trap_tval_o;
          rec.first_trap_cycle = uint64_t(i);
          rec.redir_pc = dut_->o_redirect_pc_o;
          rec.head_valid = dut_->o_dbg_head_valid_o;
        }
        rec.traps++;
      }
      if (mem.finished()) {
        for (int d = 0; d < kDrainCycles; d++) Cycle(&imem, &dmem, cache_en, false);
        break;
      }
    }
    rec.finished = mem.finished();
    rec.passed = mem.passed();
    rec.exit_code = mem.exit_code();
    rec.misaligned = dut_->o_mem_lsu_misaligned_o;
    rec.dmem_beats = 0;
    rec.mem_scratch = ReadQ(&mem, kScratch);
    uint64_t b = 0;
    mem.Read(kScratch + 8, 1, &b);
    rec.mem_scratch_p8 = uint8_t(b & 0xff);
    rec.result0 = ReadQ(&mem, kScratch + 0x20);
    rec.result1 = ReadQ(&mem, kScratch + 0x28);
    rec.result2 = ReadQ(&mem, kScratch + 0x30);
    rec.stopped = dut_->o_stopped_o;
    rec.illegal = dut_->o_illegal_o;
    rec.unsupported = dut_->o_unsupported_o;
    rec.head_pc = dut_->o_dbg_head_pc_o;
    rec.redirect = dut_->o_redirect_o;
    rec.commit = dut_->o_commit_o;
    rec.deliver_pc = dut_->o_dbg_deliver_pc_o;
    rec.deliver_bits = dut_->o_dbg_deliver_bits_o;
    rec.deliver_valid = dut_->o_dbg_deliver_valid_o;
    rec.trap_epc = dut_->o_trap_epc_o;
    rec.trap_cause = dut_->o_trap_cause_o;
    rec.trap_tval = dut_->o_trap_tval_o;
    return rec;
  }

 private:
  static uint64_t ReadQ(MemoryModel* mem, uint64_t addr) {
    uint64_t v = 0;
    if (mem->Read(addr, 8, &v) != AccessStatus::kOk) return 0;
    return v;
  }

  void Cycle(Bus* imem, Bus* dmem, bool cache_en, bool rst) {
    dut_->rst = rst ? 1 : 0;
    dut_->fab_dyn_i = 0;
    dut_->cache_en_i = cache_en ? 1 : 0;

    dut_->imem_req_ready_i = 1;
    if (imem->HasRsp()) {
      const Rsp& r = imem->Current();
      dut_->imem_rsp_valid_i = 1;
      dut_->imem_rsp_rdata_i = r.rdata;
      dut_->imem_rsp_fault_i = r.fault ? 1 : 0;
      dut_->imem_rsp_id_i = r.id;
      dut_->imem_rsp_epoch_i = r.epoch;
      dut_->imem_rsp_len_i = (r.rdata & 3u) == 3u ? 4 : 2;
    } else {
      dut_->imem_rsp_valid_i = 0;
      dut_->imem_rsp_rdata_i = 0;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = 0;
      dut_->imem_rsp_epoch_i = 0;
      dut_->imem_rsp_len_i = 0;
    }

    dut_->dmem_req_ready_i = 1;
    if (dmem->HasRsp()) {
      const Rsp& r = dmem->Current();
      dut_->dmem_rsp_valid_i = 1;
      dut_->dmem_rsp_rdata_i = r.rdata;
      dut_->dmem_rsp_fault_i = r.fault ? 1 : 0;
    } else {
      dut_->dmem_rsp_valid_i = 0;
      dut_->dmem_rsp_rdata_i = 0;
      dut_->dmem_rsp_fault_i = 0;
    }

    dut_->arb_req_valid0_i = 0;
    dut_->arb_req_valid1_i = 0;
    dut_->arb_head_valid_i = 0;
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

    if (bus_reset_.MayAccept(rst, (dut_->imem_req_valid_o != 0) &&
                                      (dut_->imem_req_ready_i != 0))) {
      Bus::Req r;
      r.we = false;
      r.addr = dut_->imem_req_addr_o;
      r.size = dut_->imem_req_size_o;
      r.id = dut_->imem_req_id_o;
      r.epoch = dut_->imem_req_epoch_o;
      r.inst = true;
      imem->Accept(r);
    }
    if (bus_reset_.MayDeliver(rst) && (dut_->imem_rsp_valid_i != 0) &&
        (dut_->imem_rsp_ready_o != 0)) {
      imem->Pop();
    }
    imem->Advance();

    if (bus_reset_.MayAccept(rst, (dut_->dmem_req_valid_o != 0) &&
                                      (dut_->dmem_req_ready_i != 0))) {
      Bus::Req r;
      r.we = dut_->dmem_req_we_o != 0;
      r.addr = dut_->dmem_req_addr_o;
      r.size = dut_->dmem_req_size_o;
      r.wstrb = uint8_t(dut_->dmem_req_wstrb_o);
      r.wdata = dut_->dmem_req_wdata_o;
      dmem->Accept(r);
    }
    if (bus_reset_.MayDeliver(rst) && (dut_->dmem_rsp_valid_i != 0) &&
        (dut_->dmem_rsp_ready_o != 0)) {
      dmem->Pop();
    }
    dmem->Advance();

    dut_->clk = 0;
    dut_->eval();
    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();
  }

  Vmosaic_core_tb* dut_;
  mosaic::BusResetGate bus_reset_;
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

  // Derived from the program's byte-by-byte effect, not from the DUT:
  //   after sd:                 bytes 0..7 = 88 77 66 55 44 33 22 11
  //   lw +3 -> 0x22334455, +1 -> 0x22334456; sw +3 writes 56 44 33 22 at 3..6
  //   sw +5 (0x22334556) writes 56 45 33 22 at 5..8
  //   lw +5 -> 0x22334556;  lh +7 (bytes 7,8 = 33,22) -> 0x2233
  //   final doubleword at 0..7 = 88 77 66 56 44 56 45 33 = 0x3345564456667788
  const uint64_t kExpectResult0 = 0x22334455ull;
  const uint64_t kExpectResult1 = 0x22334556ull;
  const uint64_t kExpectResult2 = 0x2233ull;
  const uint64_t kExpectScratch = 0x3345564456667788ull;
  const uint8_t kExpectScratchP8 = 0x22u;

  bool passed = true;
  std::string detail;
  try {
    CoreRun run(&dut);
    RunRec on = run.Run(true);
    RunRec off = run.Run(false);

    auto check = [&](bool ok, const std::string& what, const std::string& d) {
      if (!ok) {
        passed = false;
        reporter.Mismatch(what, "Zicclsm core result", d);
      }
      reporter.Check(ok, what);
    };

    check(on.traps == 0, "no-trap",
          "cache on raised " + std::to_string(on.traps) + " trap(s), first cause " +
              std::to_string(on.first_trap_cause));
    check(off.traps == 0, "no-trap-off",
          "cache off raised " + std::to_string(off.traps) + " trap(s), first cause " +
              std::to_string(off.first_trap_cause));
    check(on.misaligned == 0 && off.misaligned == 0, "no-misaligned-trap",
          "the endpoint counted a misaligned trap: on=" +
              std::to_string(on.misaligned) + " off=" + std::to_string(off.misaligned));

    check(on.finished && on.passed && on.exit_code == 1, "exit-protocol",
          "cache on: finished=" + std::to_string(on.finished) + " passed=" +
              std::to_string(on.passed) + " exit=" + std::to_string(on.exit_code));
    check(off.finished && off.passed && off.exit_code == 1, "exit-protocol-off",
          "cache off: finished=" + std::to_string(off.finished) + " passed=" +
              std::to_string(off.passed) + " exit=" + std::to_string(off.exit_code));
    for (const auto& pair : std::vector<std::pair<const char*, RunRec>>{
             {"cache-on", on}, {"cache-off", off}}) {
      const char* which = pair.first;
      const RunRec& r = pair.second;
      check(r.result0 == kExpectResult0, std::string(which) + ":result0",
            mosaic::Hex(r.result0) + ", expected " + mosaic::Hex(kExpectResult0));
      check(r.result1 == kExpectResult1, std::string(which) + ":result1",
            mosaic::Hex(r.result1) + ", expected " + mosaic::Hex(kExpectResult1));
      check(r.result2 == kExpectResult2, std::string(which) + ":result2",
            mosaic::Hex(r.result2) + ", expected " + mosaic::Hex(kExpectResult2));
      check(r.mem_scratch == kExpectScratch, std::string(which) + ":scratch",
            mosaic::Hex(r.mem_scratch) + ", expected " + mosaic::Hex(kExpectScratch));
      check(r.mem_scratch_p8 == kExpectScratchP8, std::string(which) + ":scratch+8",
            mosaic::Hex(r.mem_scratch_p8) + ", expected " +
                mosaic::Hex(kExpectScratchP8));
    }
    check(on.mem_scratch == off.mem_scratch && on.result0 == off.result0 &&
              on.result1 == off.result1 && on.result2 == off.result2,
          "cache-on-off-agree",
          "the cache on/off runs disagree on the architectural result");

    detail = "Zicclsm at the core: misaligned load/store in cacheable RAM retire "
             "and produce the right bytes through the L1 path (cache on and off); "
             "no misaligned trap";
  } catch (const std::string& e) {
    reporter.Mismatch("setup", "the case runs", e);
    passed = false;
    detail = "setup failed: " + e;
  } catch (const std::exception& e) {
    reporter.Mismatch("setup", "the case runs", e.what());
    passed = false;
    detail = "setup failed: " + std::string(e.what());
  }

  dut.final();
  reporter.Check(passed, "no Zicclsm core contract violation");
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
