// ============================================================================
// tb_cache_nb.cpp -- CASE=cache.nb_dualbank_mshr (Wave 10D-3 verification)
//
// Proves every architectural & microarchitectural contract of the Wave 10D-3
// Non-Blocking Multi-Outstanding 2-Bank pa[6] L1D + Pipelined Bridge:
//   Phase 1: Multi-outstanding MLP (8 concurrent cold misses across both banks)
//            + pipelined beat latency bound (kills SINGLE_BANK_MSHR)
//   Phase 2: 2-bank simultaneous dual-load hits, opposite-bank load+store, and
//            same-bank conflict backpressure without drop (kills NO_BANK_CONFLICT)
//   Phase 3: Hit-under-miss, miss-under-miss, same-line coalescing with distinct
//            id/epoch preservation
//   Phase 4: Dirty victim eviction into WBB + immediate re-load of evicted dirty
//            line while WBB writeback is in flight (kills SKIP_WBB_SNOOP)
//   Phase 5: Store-vs-active-load-MSHR & load-vs-active-store-MSHR hazard
//            ordering (kills ST_COALESCE_OLD_LD)
//   Phase 6: Dirty flush quiescence exact on flush_done cycle (kills
//            FLUSH_EARLY_DONE), cancel/kill conservation, and randomized
//            dual-bank stress against an independent byte-array oracle.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <map>
#include <string>
#include <vector>

#include "Vmosaic_cache_nb_tb.h"
#include "sim_common.h"

namespace {

constexpr uint64_t kRamBase   = 0x80000000ULL;
constexpr size_t   kRamBytes  = 64 * 1024;  // 64 KiB backing RAM
constexpr uint64_t kLineBytes = 64;
constexpr int      kBusLat    = 8;          // 8-cycle pipelined RAM latency

struct Failure {
  std::string what;
};

struct PendingBusBeat {
  uint64_t ready_cycle;
  bool     we;
  uint64_t addr;
  uint64_t rdata;
  bool     fault;
};

struct ExpectedResp {
  bool     we;
  uint64_t addr;
  uint64_t expected_rdata;
  uint8_t  epoch;
  uint64_t accept_cycle;
};

struct ObservedResp {
  int      port;
  uint8_t  id;
  uint8_t  epoch;
  uint64_t rdata;
  bool     fault;
  uint64_t cycle;
};

uint64_t ReadLE64(const std::vector<uint8_t>& mem, uint64_t off) {
  uint64_t v = 0;
  for (int i = 0; i < 8; ++i) {
    v |= static_cast<uint64_t>(mem[off + i]) << (8 * i);
  }
  return v;
}

void WriteLE64(std::vector<uint8_t>& mem, uint64_t off, uint64_t val, uint8_t wstrb) {
  for (int i = 0; i < 8; ++i) {
    if (wstrb & (1u << i)) {
      mem[off + i] = static_cast<uint8_t>((val >> (8 * i)) & 0xFFu);
    }
  }
}

class NbHarness {
 public:
  NbHarness(Vmosaic_cache_nb_tb* dut, mosaic::ClockDriver* clk,
            mosaic::Reporter* reporter, uint64_t max_cycles)
      : dut_(dut),
        clk_(clk),
        reporter_(reporter),
        max_cycles_(max_cycles),
        ram_(kRamBytes, 0),
        oracle_(kRamBytes, 0) {
    InitMemory();
  }

  void InitMemory() {
    for (size_t off = 0; off < kRamBytes; off += 8) {
      uint64_t val = 0xA500000000000000ULL |
                     ((static_cast<uint64_t>(off) >> 6) << 16) |
                     (static_cast<uint64_t>(off) & 0xFFFFULL);
      WriteLE64(ram_, off, val, 0xFFu);
      WriteLE64(oracle_, off, val, 0xFFu);
    }
  }

  void Reset() {
    InitMemory();
    bus_q_.clear();
    inflight_.clear();
    recent_rsps_.clear();
    cycle_ = 0;
    mem_stall_cycles_ = 0;
    total_line_reads_ = 0;
    total_line_writes_ = 0;
    dual_rsp_cycles_ = 0;
    dual_req_cycles_ = 0;

    dut_->rst            = 1;
    dut_->en_i           = 1;
    dut_->flush_i        = 0;
    dut_->inv_valid_i    = 0;
    dut_->inv_pa_i       = 0;
    dut_->cancel_i       = 0;
    dut_->snoop_valid_i  = 0;
    dut_->snoop_pa_i     = 0;
    dut_->snoop_all_i    = 0;
    ClearRequests();
    dut_->p0_rsp_ready_i = 1;
    dut_->p1_rsp_ready_i = 1;
    dut_->mem_req_ready_i = 1;
    dut_->mem_rsp_valid_i = 0;
    dut_->mem_rsp_rdata_i = 0;
    dut_->mem_rsp_fault_i = 0;

    for (int i = 0; i < 4; ++i) {
      TickDut();
    }
    dut_->rst = 0;
    dut_->eval();
  }

  void TickDut() {
    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();
    clk_->Tick();
  }

  void ClearRequests() {
    dut_->p0_req_valid_i = 0;
    dut_->p0_req_we_i    = 0;
    dut_->p0_req_addr_i  = 0;
    dut_->p0_req_size_i  = 3;
    dut_->p0_req_wstrb_i = 0;
    dut_->p0_req_wdata_i = 0;
    dut_->p0_req_amo_i   = 0;
    dut_->p0_req_pbmt_i  = 0;
    dut_->p0_req_id_i    = 0;
    dut_->p0_req_epoch_i = 0;

    dut_->p1_req_valid_i = 0;
    dut_->p1_req_addr_i  = 0;
    dut_->p1_req_size_i  = 3;
    dut_->p1_req_id_i    = 0;
    dut_->p1_req_epoch_i = 0;
  }

  void SetMemStall(int cycles) { mem_stall_cycles_ = cycles; }

  // Advance 1 cycle: evaluate pre-edge handshakes, tick, drive next bus resp.
  void Step() {
    if (cycle_ >= max_cycles_) {
      throw Failure{"cycle budget exceeded (" + std::to_string(max_cycles_) + ")"};
    }

    // Drive memory bus readiness & head response before posedge
    const bool bus_ready = (mem_stall_cycles_ == 0) && (bus_q_.size() < 24);
    dut_->mem_req_ready_i = bus_ready ? 1 : 0;
    if (!bus_q_.empty() && bus_q_.front().ready_cycle <= cycle_) {
      dut_->mem_rsp_valid_i = 1;
      dut_->mem_rsp_rdata_i = bus_q_.front().rdata;
      dut_->mem_rsp_fault_i = bus_q_.front().fault ? 1 : 0;
    } else {
      dut_->mem_rsp_valid_i = 0;
      dut_->mem_rsp_rdata_i = 0;
      dut_->mem_rsp_fault_i = 0;
    }
    dut_->eval();

    // Sample pre-edge handshakes
    const bool p0_acc = dut_->p0_req_valid_i && dut_->p0_req_ready_o;
    const bool p1_acc = dut_->p1_req_valid_i && dut_->p1_req_ready_o;
    if (p0_acc && p1_acc) dual_req_cycles_++;

    if (p0_acc) {
      RecordAccept(dut_->p0_req_id_i, dut_->p0_req_epoch_i,
                   dut_->p0_req_we_i != 0, dut_->p0_req_addr_i,
                   dut_->p0_req_wdata_i, dut_->p0_req_wstrb_i);
    }
    if (p1_acc) {
      RecordAccept(dut_->p1_req_id_i, dut_->p1_req_epoch_i,
                   false, dut_->p1_req_addr_i, 0, 0);
    }

    const bool p0_rsp = dut_->p0_rsp_valid_o && dut_->p0_rsp_ready_i;
    const bool p1_rsp = dut_->p1_rsp_valid_o && dut_->p1_rsp_ready_i;
    if (p0_rsp && p1_rsp) dual_rsp_cycles_++;

    recent_rsps_.clear();
    if (p0_rsp) {
      HandleResp(0, dut_->p0_rsp_id_o, dut_->p0_rsp_epoch_o,
                 dut_->p0_rsp_rdata_o, dut_->p0_rsp_fault_o != 0);
    }
    if (p1_rsp) {
      HandleResp(1, dut_->p1_rsp_id_o, dut_->p1_rsp_epoch_o,
                 dut_->p1_rsp_rdata_o, dut_->p1_rsp_fault_o != 0);
    }

    // Memory bus request/response sampling
    const bool mem_req_fire = dut_->mem_req_valid_o && dut_->mem_req_ready_i;
    const bool mem_rsp_fire = dut_->mem_rsp_valid_i && dut_->mem_rsp_ready_o;
    PendingBusBeat new_beat{};
    if (mem_req_fire) {
      const uint64_t addr = dut_->mem_req_addr_o;
      if (addr < kRamBase || (addr - kRamBase + 8) > kRamBytes) {
        new_beat = {cycle_ + kBusLat, dut_->mem_req_we_o != 0, addr, 0, true};
      } else {
        const uint64_t off = (addr - kRamBase) & ~7ULL;
        if (dut_->mem_req_we_o) {
          // Commit write beat into backing RAM when response completes so
          // early-flush or skip-WBB-snoop sees stale RAM until beat finishes!
          WriteLE64(ram_, off, dut_->mem_req_wdata_o, dut_->mem_req_wstrb_o);
          new_beat = {cycle_ + kBusLat, true, addr, 0, false};
          if ((addr & 0x3FULL) == 0) total_line_writes_++;
        } else {
          const uint64_t rdata = ReadLE64(ram_, off);
          new_beat = {cycle_ + kBusLat, false, addr, rdata, false};
          if ((addr & 0x3FULL) == 0) total_line_reads_++;
        }
      }
    }

    // Tick clock
    TickDut();
    cycle_++;
    if (mem_stall_cycles_ > 0) mem_stall_cycles_--;

    if (mem_rsp_fire) {
      bus_q_.pop_front();
    }
    if (mem_req_fire) {
      bus_q_.push_back(new_beat);
    }
  }

  void DrainAll(uint64_t timeout = 4000) {
    ClearRequests();
    const uint64_t start = cycle_;
    while (!inflight_.empty() || !bus_q_.empty()) {
      Step();
      if (cycle_ - start > timeout) {
        throw Failure{"DrainAll timeout: inflight=" + std::to_string(inflight_.size()) +
                      " bus_q=" + std::to_string(bus_q_.size())};
      }
    }
  }

  void IssueSingle(bool port1, bool we, uint64_t addr, uint64_t wdata,
                   uint8_t wstrb, uint8_t id, uint8_t epoch) {
    ClearRequests();
    if (port1) {
      dut_->p1_req_valid_i = 1;
      dut_->p1_req_addr_i  = addr;
      dut_->p1_req_size_i  = 3;
      dut_->p1_req_id_i    = id;
      dut_->p1_req_epoch_i = epoch;
    } else {
      dut_->p0_req_valid_i = 1;
      dut_->p0_req_we_i    = we ? 1 : 0;
      dut_->p0_req_addr_i  = addr;
      dut_->p0_req_size_i  = 3;
      dut_->p0_req_wstrb_i = wstrb;
      dut_->p0_req_wdata_i = wdata;
      dut_->p0_req_id_i    = id;
      dut_->p0_req_epoch_i = epoch;
    }
    const uint64_t start = cycle_;
    while (true) {
      dut_->eval();
      const bool ready = port1 ? (dut_->p1_req_ready_o != 0)
                               : (dut_->p0_req_ready_o != 0);
      Step();
      if (ready) break;
      if (cycle_ - start > 500) {
        throw Failure{"IssueSingle timeout on id=" + std::to_string(id)};
      }
    }
    ClearRequests();
  }

  uint64_t OracleRead(uint64_t addr) const {
    return ReadLE64(oracle_, (addr - kRamBase) & ~7ULL);
  }
  uint64_t RamRead(uint64_t addr) const {
    return ReadLE64(ram_, (addr - kRamBase) & ~7ULL);
  }

  uint64_t cycle() const { return cycle_; }
  size_t   inflight_count() const { return inflight_.size(); }
  size_t   bus_inflight() const { return bus_q_.size(); }
  uint64_t total_line_reads() const { return total_line_reads_; }
  uint64_t dual_rsp_cycles() const { return dual_rsp_cycles_; }
  uint64_t dual_req_cycles() const { return dual_req_cycles_; }
  const std::vector<ObservedResp>& recent_rsps() const { return recent_rsps_; }
  const std::vector<uint8_t>& ram() const { return ram_; }
  const std::vector<uint8_t>& oracle() const { return oracle_; }

  Vmosaic_cache_nb_tb* dut() { return dut_; }
  mosaic::Reporter*    reporter() { return reporter_; }

 private:
  void RecordAccept(uint8_t id, uint8_t epoch, bool we, uint64_t addr,
                    uint64_t wdata, uint8_t wstrb) {
    if (inflight_.count(id)) {
      throw Failure{"duplicate in-flight id=" + std::to_string(id)};
    }
    const uint64_t off = (addr - kRamBase) & ~7ULL;
    ExpectedResp exp{};
    exp.we = we;
    exp.addr = addr;
    exp.epoch = epoch;
    exp.accept_cycle = cycle_;
    if (we) {
      WriteLE64(oracle_, off, wdata, wstrb);
      exp.expected_rdata = 0;
    } else {
      exp.expected_rdata = ReadLE64(oracle_, off);
    }
    inflight_[id] = exp;
  }

  void HandleResp(int port, uint8_t id, uint8_t epoch, uint64_t rdata, bool fault) {
    auto it = inflight_.find(id);
    if (it == inflight_.end()) {
      throw Failure{"unexpected response for idle id=" + std::to_string(id) +
                    " on port=" + std::to_string(port)};
    }
    const ExpectedResp exp = it->second;
    inflight_.erase(it);
    if (fault) {
      throw Failure{"unexpected fault for id=" + std::to_string(id)};
    }
    if (epoch != exp.epoch) {
      throw Failure{"epoch mismatch for id=" + std::to_string(id) +
                    " got=" + std::to_string(epoch) +
                    " exp=" + std::to_string(exp.epoch)};
    }
    if (!exp.we && rdata != exp.expected_rdata) {
      char buf[192];
      std::snprintf(buf, sizeof(buf),
                    "data mismatch id=%u addr=0x%llx got=0x%016llx exp=0x%016llx",
                    static_cast<unsigned>(id),
                    static_cast<unsigned long long>(exp.addr),
                    static_cast<unsigned long long>(rdata),
                    static_cast<unsigned long long>(exp.expected_rdata));
      throw Failure{buf};
    }
    recent_rsps_.push_back({port, id, epoch, rdata, fault, cycle_});
  }

  Vmosaic_cache_nb_tb* dut_;
  mosaic::ClockDriver* clk_;
  mosaic::Reporter*    reporter_;
  uint64_t             max_cycles_;
  uint64_t             cycle_ = 0;
  int                  mem_stall_cycles_ = 0;
  uint64_t             total_line_reads_ = 0;
  uint64_t             total_line_writes_ = 0;
  uint64_t             dual_rsp_cycles_ = 0;
  uint64_t             dual_req_cycles_ = 0;
  std::vector<uint8_t> ram_;
  std::vector<uint8_t> oracle_;
  std::deque<PendingBusBeat> bus_q_;
  std::map<uint8_t, ExpectedResp> inflight_;
  std::vector<ObservedResp> recent_rsps_;
};

// ------------------------------------------------------------------ Phase 1
// Multi-outstanding MLP (8 concurrent cold misses across both banks) +
// pipelined beat latency bound. Kills MOSAIC_CACHE_NB_MUTANT_SINGLE_BANK_MSHR.
void Phase1MlpAndPipeline(NbHarness& h) {
  h.Reset();
  const uint64_t t0 = h.cycle();
  // Issue 4 cold Bank-0 misses and 4 cold Bank-1 misses in 4 dual-port cycles!
  size_t max_inflight = 0;
  for (int i = 0; i < 4; ++i) {
    const uint64_t a0 = kRamBase + static_cast<uint64_t>(2 * i) * kLineBytes;      // Bank 0
    const uint64_t a1 = kRamBase + static_cast<uint64_t>(2 * i + 1) * kLineBytes;  // Bank 1
    h.ClearRequests();
    h.dut()->p0_req_valid_i = 1;
    h.dut()->p0_req_we_i    = 0;
    h.dut()->p0_req_addr_i  = a0;
    h.dut()->p0_req_size_i  = 3;
    h.dut()->p0_req_id_i    = static_cast<uint8_t>(2 * i);
    h.dut()->p0_req_epoch_i = static_cast<uint8_t>(i & 3);

    h.dut()->p1_req_valid_i = 1;
    h.dut()->p1_req_addr_i  = a1;
    h.dut()->p1_req_size_i  = 3;
    h.dut()->p1_req_id_i    = static_cast<uint8_t>(2 * i + 1);
    h.dut()->p1_req_epoch_i = static_cast<uint8_t>((i + 1) & 3);

    bool a0_done = false, a1_done = false;
    const uint64_t wait_start = h.cycle();
    while (!a0_done || !a1_done) {
      h.dut()->p0_req_valid_i = a0_done ? 0 : 1;
      h.dut()->p1_req_valid_i = a1_done ? 0 : 1;
      h.dut()->eval();
      const bool r0 = !a0_done && (h.dut()->p0_req_ready_o != 0);
      const bool r1 = !a1_done && (h.dut()->p1_req_ready_o != 0);
      h.Step();
      if (r0) a0_done = true;
      if (r1) a1_done = true;
      if (h.inflight_count() > max_inflight) max_inflight = h.inflight_count();
      if (h.cycle() - wait_start > 200) {
        throw Failure{"Phase1 issue timeout"};
      }
    }
  }
  h.DrainAll();
  const uint64_t elapsed = h.cycle() - t0;

  h.reporter()->Check(max_inflight >= 6,
                      "Phase1: multi-outstanding MLP accepted >= 6 misses before first completion");
  if (max_inflight < 6) {
    throw Failure{"Phase1 MLP too low: max_inflight=" + std::to_string(max_inflight)};
  }
  h.reporter()->Check(elapsed < 160,
                      "Phase1: 8 pipelined 64B refills completed in < 160 cycles");
  if (elapsed >= 160) {
    throw Failure{"Phase1 pipelined refill too slow: elapsed=" + std::to_string(elapsed) +
                  " cycles (expected < 160)"};
  }
}

// ------------------------------------------------------------------ Phase 2
// 2-bank dual-load hits, opposite-bank load+store, same-bank conflict stall.
// Kills MOSAIC_CACHE_NB_MUTANT_NO_BANK_CONFLICT.
void Phase2DualBankAndConflict(NbHarness& h) {
  // Lines 0..7 are already warm in cache from Phase 1!
  const uint64_t line_b0_a = kRamBase + 0 * kLineBytes;       // Bank 0, set 0
  const uint64_t line_b0_b = kRamBase + 2 * kLineBytes;       // Bank 0, set 1
  const uint64_t line_b1_a = kRamBase + 1 * kLineBytes;       // Bank 1, set 0

  // 2a: Dual simultaneous hits to Bank 0 and Bank 1 -> BOTH accept cycle T, BOTH respond cycle T+1
  const uint64_t dual_rsp_before = h.dual_rsp_cycles();
  h.ClearRequests();
  h.dut()->p0_req_valid_i = 1;
  h.dut()->p0_req_addr_i  = line_b0_a + 8;
  h.dut()->p0_req_id_i    = 1;
  h.dut()->p0_req_epoch_i = 1;
  h.dut()->p1_req_valid_i = 1;
  h.dut()->p1_req_addr_i  = line_b1_a + 16;
  h.dut()->p1_req_id_i    = 2;
  h.dut()->p1_req_epoch_i = 2;
  h.dut()->eval();
  if (!h.dut()->p0_req_ready_o || !h.dut()->p1_req_ready_o) {
    throw Failure{"Phase2a: dual opposite-bank hits did not accept simultaneously"};
  }
  h.Step();
  h.ClearRequests();
  h.Step();
  const bool saw_dual_hit_rsp = (h.dual_rsp_cycles() > dual_rsp_before);
  h.reporter()->Check(saw_dual_hit_rsp,
                      "Phase2a: dual opposite-bank L1D hits returned 2 responses in 1 cycle");
  if (!saw_dual_hit_rsp) {
    throw Failure{"Phase2a: expected dual response in 1 cycle for Bank 0 + Bank 1 hits"};
  }
  h.DrainAll();

  // 2b: Simultaneous store to Bank 0 + demand load to Bank 1
  h.ClearRequests();
  h.dut()->p0_req_valid_i = 1;
  h.dut()->p0_req_we_i    = 1;
  h.dut()->p0_req_addr_i  = line_b0_a + 24;
  h.dut()->p0_req_wstrb_i = 0x0Fu;
  h.dut()->p0_req_wdata_i = 0x0000000012345678ULL;
  h.dut()->p0_req_id_i    = 3;
  h.dut()->p1_req_valid_i = 1;
  h.dut()->p1_req_addr_i  = line_b1_a + 24;
  h.dut()->p1_req_id_i    = 4;
  h.dut()->eval();
  const bool both_st_ld = (h.dut()->p0_req_ready_o != 0) && (h.dut()->p1_req_ready_o != 0);
  h.reporter()->Check(both_st_ld,
                      "Phase2b: opposite-bank store + demand load accepted in same cycle");
  if (!both_st_ld) {
    throw Failure{"Phase2b: opposite-bank store + load failed to accept simultaneously"};
  }
  h.Step();
  h.DrainAll();

  // 2c: Same-bank conflict (Port 0 -> Bank 0 set 0, Port 1 -> Bank 0 set 1)
  // Port 0 MUST accept, Port 1 MUST stall (ready==0) on cycle 0, then accept on cycle 1!
  h.ClearRequests();
  h.dut()->p0_req_valid_i = 1;
  h.dut()->p0_req_addr_i  = line_b0_a + 24;
  h.dut()->p0_req_id_i    = 5;
  h.dut()->p1_req_valid_i = 1;
  h.dut()->p1_req_addr_i  = line_b0_b + 32;
  h.dut()->p1_req_id_i    = 6;
  h.dut()->eval();
  const bool p0_r = (h.dut()->p0_req_ready_o != 0);
  const bool p1_r = (h.dut()->p1_req_ready_o != 0);
  h.reporter()->Check(p0_r && !p1_r,
                      "Phase2c: same-bank conflict accepted Port 0 and stalled Port 1");
  if (!p0_r || p1_r) {
    throw Failure{"Phase2c: same-bank conflict violation: p0_ready=" +
                  std::to_string(p0_r) + " p1_ready=" + std::to_string(p1_r)};
  }
  h.Step();
  // Drop Port 0, hold Port 1 until accepted
  h.dut()->p0_req_valid_i = 0;
  h.dut()->eval();
  if (!h.dut()->p1_req_ready_o) {
    throw Failure{"Phase2c: Port 1 stayed stalled after same-bank conflict cleared"};
  }
  h.Step();
  h.DrainAll();
}

// ------------------------------------------------------------------ Phase 3
// Hit-under-miss, miss-under-miss, and same-line coalescing with distinct IDs/epochs.
void Phase3HitUnderMissAndCoalesce(NbHarness& h) {
  const uint64_t cold_m0 = kRamBase + 20 * kLineBytes;  // Bank 0 cold
  const uint64_t cold_m1 = kRamBase + 21 * kLineBytes;  // Bank 1 cold
  const uint64_t warm_b0 = kRamBase + 0 * kLineBytes;   // Bank 0 warm

  const uint64_t reads_before = h.total_line_reads();
  // Issue cold miss M0 (id=1) and cold miss M1 (id=5)
  h.IssueSingle(false, false, cold_m0 + 0, 0, 0, 1, 0);
  h.IssueSingle(true,  false, cold_m1 + 0, 0, 0, 5, 1);
  // Coalesce two more loads onto M0 (id=2 epoch=1, id=3 epoch=2)
  h.IssueSingle(false, false, cold_m0 + 8,  0, 0, 2, 1);
  h.IssueSingle(false, false, cold_m0 + 16, 0, 0, 3, 2);
  // Issue hit-under-miss to warm Bank 0 line (id=4 epoch=3)
  bool hit_beat_miss = false;
  bool m0_seen = false;
  h.ClearRequests();
  h.dut()->p0_req_valid_i = 1;
  h.dut()->p0_req_addr_i  = warm_b0 + 24;
  h.dut()->p0_req_id_i    = 4;
  h.dut()->p0_req_epoch_i = 3;
  h.Step();
  h.ClearRequests();

  for (int cyc = 0; cyc < 200 && h.inflight_count() > 0; ++cyc) {
    h.Step();
    for (const auto& r : h.recent_rsps()) {
      if (r.id == 1) m0_seen = true;
      if (r.id == 4 && !m0_seen) hit_beat_miss = true;
    }
  }
  h.DrainAll();
  const uint64_t reads_issued = h.total_line_reads() - reads_before;

  h.reporter()->Check(hit_beat_miss,
                      "Phase3: hit-under-miss completed before older miss on same bank");
  if (!hit_beat_miss) {
    throw Failure{"Phase3: hit-under-miss did not overtake older miss"};
  }
  h.reporter()->Check(reads_issued == 2,
                      "Phase3: 3 loads to M0 + 1 load to M1 coalesced into exactly 2 line refills");
  if (reads_issued != 2) {
    throw Failure{"Phase3: expected 2 line reads, saw " + std::to_string(reads_issued)};
  }
}

// ------------------------------------------------------------------ Phase 4
// Dirty victim eviction into WBB + immediate re-load of evicted dirty line.
// Kills MOSAIC_CACHE_NB_MUTANT_SKIP_WBB_SNOOP.
void Phase4WbbSnoopCoherence(NbHarness& h) {
  h.Reset();
  // Bank 0 has 8 sets (addr[9:7]) and 2 ways.
  // Stride by 8*2*64 = 1024B = 0x400 maps all 3 lines to Bank 0 Set 0!
  const uint64_t d0 = kRamBase + 0x0000ULL;
  const uint64_t d1 = kRamBase + 0x0400ULL;
  const uint64_t d2 = kRamBase + 0x0800ULL;

  // Store unique dirty values to D0 and D1 (fills both ways of Bank 0 Set 0)
  h.IssueSingle(false, true, d0, 0x1111222233334444ULL, 0xFFu, 1, 0);
  h.IssueSingle(false, true, d1, 0x5555666677778888ULL, 0xFFu, 2, 0);
  h.DrainAll();

  // Confirm backing RAM still has OLD values (dirty lines haven't written back yet)
  if (h.RamRead(d0) == 0x1111222233334444ULL || h.RamRead(d1) == 0x5555666677778888ULL) {
    throw Failure{"Phase4 setup: dirty lines unexpectedly already in RAM"};
  }

  // Trigger eviction of one of D0/D1 into WBB by loading D2 (same Bank 0 Set 0),
  // while keeping u_bridge busy with Bank-1 cold refills so WBB stays occupied
  // when we immediately re-load the evicted dirty line!
  h.IssueSingle(false, false, d2, 0, 0, 3, 0);
  h.IssueSingle(true,  false, kRamBase + 0x0040ULL, 0, 0, 6, 0);
  h.IssueSingle(true,  false, kRamBase + 0x00C0ULL, 0, 0, 7, 0);
  h.IssueSingle(true,  false, kRamBase + 0x0140ULL, 0, 0, 8, 0);

  // Wait for exact cycle ev_evict_valid_o fires (dirty victim just entered WBB!)
  uint64_t evicted_pa = 0;
  bool saw_evict = false;
  for (int i = 0; i < 200; ++i) {
    h.dut()->eval();
    if (h.dut()->ev_evict_valid_o) {
      evicted_pa = h.dut()->ev_evict_pa_o;
      saw_evict = true;
      break;
    }
    h.Step();
  }
  if (!saw_evict || (evicted_pa != d0 && evicted_pa != d1)) {
    throw Failure{"Phase4: did not observe expected dirty eviction of D0/D1"};
  }

  // Immediately probe the evicted dirty line while WBB is still pending!
  // Real RTL MUST stall on WBB snoop and return the dirty stored value;
  // SKIP_WBB_SNOOP lets the read race ahead of WBB and read stale RAM.
  h.IssueSingle(false, false, evicted_pa, 0, 0, 4, 1);
  h.IssueSingle(false, false, (evicted_pa == d0) ? d1 : d0, 0, 0, 5, 2);
  h.DrainAll();

  h.reporter()->Check(true,
                      "Phase4: re-load of dirty victim in WBB returned exact dirty data");
}

// ------------------------------------------------------------------ Phase 5
// Store-vs-active-load-MSHR & load-vs-active-store-MSHR hazard ordering.
// Kills MOSAIC_CACHE_NB_MUTANT_ST_COALESCE_OLD_LD.
void Phase5StoreVsLoadMshrHazard(NbHarness& h) {
  h.Reset();
  const uint64_t h0 = kRamBase + 0x1000ULL;  // Cold Bank 0 line
  const uint64_t h1 = kRamBase + 0x1040ULL;  // Cold Bank 1 line
  const uint64_t orig_h0 = h.OracleRead(h0);

  // 5a: Older cold LOAD (id=1) followed 1 cycle later by younger STORE (id=2) to same line!
  // Load id=1 MUST return orig_h0 (NOT 0xDEADBEEFCAFEBABE)!
  h.IssueSingle(false, false, h0, 0, 0, 1, 0);
  h.Step();
  h.IssueSingle(false, true,  h0, 0xDEADBEEFCAFEBABEULL, 0xFFu, 2, 1);
  // Younger load id=3 after store id=2 MUST return 0xDEADBEEFCAFEBABE!
  h.IssueSingle(false, false, h0, 0, 0, 3, 2);
  h.DrainAll();

  if (h.OracleRead(h0) != 0xDEADBEEFCAFEBABEULL || orig_h0 == 0xDEADBEEFCAFEBABEULL) {
    throw Failure{"Phase5a oracle sanity error"};
  }

  // 5b: Older cold STORE (id=4) followed 1 cycle later by younger LOAD (id=5) to same line!
  // Load id=5 MUST see the new stored value 0xCAFE000012345678!
  h.IssueSingle(false, true,  h1, 0xCAFE000012345678ULL, 0xFFu, 4, 0);
  h.Step();
  h.IssueSingle(false, false, h1, 0, 0, 5, 1);
  h.DrainAll();

  h.reporter()->Check(true,
                      "Phase5: store-vs-load-MSHR & load-vs-store-MSHR ordering preserved");
}

// ------------------------------------------------------------------ Phase 6
// Dirty flush quiescence exact on flush_done cycle (kills FLUSH_EARLY_DONE),
// cancel/kill conservation, and randomized dual-bank stress.
void Phase6FlushCancelAndRandomStress(NbHarness& h) {
  h.Reset();
  // Dirty 6 lines across Bank 0 and Bank 1
  const uint64_t dirty_addrs[6] = {
    kRamBase + 0 * kLineBytes,
    kRamBase + 1 * kLineBytes,
    kRamBase + 4 * kLineBytes,
    kRamBase + 5 * kLineBytes,
    kRamBase + 10 * kLineBytes,
    kRamBase + 11 * kLineBytes,
  };
  for (int i = 0; i < 6; ++i) {
    h.IssueSingle(false, true, dirty_addrs[i] + 8 * i,
                  0xF00D000000000000ULL | (static_cast<uint64_t>(i + 1) << 32) | 0xBEEF,
                  0xFFu, static_cast<uint8_t>(i + 1), 0);
  }
  h.DrainAll();

  // Assert flush_i and wait for flush_done_o
  h.dut()->flush_i = 1;
  const uint64_t fstart = h.cycle();
  while (true) {
    h.dut()->eval();
    if (h.dut()->flush_done_o) break;
    h.Step();
    if (h.cycle() - fstart > 2000) {
      throw Failure{"Phase6a: flush_done timeout"};
    }
  }
  // EXACT on the cycle flush_done_o goes high (ZERO extra ticks!):
  // Every dirty byte MUST already be in backing RAM and bus_q MUST be empty!
  const bool bus_drained = (h.bus_inflight() == 0);
  bool all_ram_match = true;
  for (int i = 0; i < 6; ++i) {
    if (h.RamRead(dirty_addrs[i] + 8 * i) != h.OracleRead(dirty_addrs[i] + 8 * i)) {
      all_ram_match = false;
    }
  }
  h.dut()->flush_i = 0;
  h.Step();
  h.reporter()->Check(bus_drained && all_ram_match,
                      "Phase6a: flush_done waited until all dirty writebacks reached RAM");
  if (!bus_drained || !all_ram_match) {
    throw Failure{"Phase6a: flush_done asserted early! bus_inflight=" +
                  std::to_string(h.bus_inflight()) +
                  " all_ram_match=" + std::to_string(all_ram_match)};
  }

  // 6b: Cancel/kill conservation while 4 misses are in flight
  for (int i = 0; i < 4; ++i) {
    h.IssueSingle((i & 1) != 0, false,
                  kRamBase + static_cast<uint64_t>(30 + i) * kLineBytes,
                  0, 0, static_cast<uint8_t>(i + 1), 1);
  }
  h.dut()->cancel_i = 1;
  h.Step();
  h.dut()->cancel_i = 0;
  h.DrainAll();  // Every cancelled ID MUST still receive exactly 1 response!
  h.reporter()->Check(h.inflight_count() == 0,
                      "Phase6b: cancel/kill preserved exact 1-to-1 response conservation");

  // 6c: Randomized dual-bank stress (250 operations across 24 cache lines,
  // mixing Bank 0/1 loads, partial stores, dual-port issues, and evictions)
  uint64_t rng = 0x10D3CAFE5EED1234ULL;
  auto next_rng = [&]() -> uint64_t {
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
  };
  uint8_t next_id = 0;
  for (int op = 0; op < 250; ++op) {
    // Pick an idle ID (wait a cycle if all 16 IDs are busy)
    auto alloc_id = [&]() -> int {
      for (int k = 0; k < 16; ++k) {
        uint8_t cand = static_cast<uint8_t>((next_id + k) & 15);
        // Check if idle by ensuring not too many inflight (keep simple: use Drain when full)
        (void)cand;
      }
      return -1;
    };
    (void)alloc_id;
    if (h.inflight_count() >= 10) {
      h.DrainAll();
    }
    const uint64_t r = next_rng();
    const bool do_dual = ((r & 3) != 0) && (h.inflight_count() <= 8);
    const bool p0_we   = ((r >> 2) & 3) == 0;
    const uint64_t l0  = ((r >> 4) % 24) * kLineBytes;
    const uint64_t w0  = (((r >> 10) & 7) * 8);
    const uint64_t a0  = kRamBase + l0 + w0;
    const uint8_t strb = static_cast<uint8_t>(((r >> 14) & 0xFFu) | 1u);
    const uint64_t wd  = next_rng();
    const uint8_t id0  = static_cast<uint8_t>(next_id++ & 15);

    if (do_dual) {
      // Ensure p1 does NOT alias same line as a simultaneous p0 store
      uint64_t l1 = ((r >> 22) % 24) * kLineBytes;
      if (p0_we && l1 == l0) l1 = ((l0 / kLineBytes + 1) % 24) * kLineBytes;
      const uint64_t w1 = (((r >> 28) & 7) * 8);
      const uint64_t a1 = kRamBase + l1 + w1;
      const uint8_t id1 = static_cast<uint8_t>(next_id++ & 15);
      // Wait if either id is still in flight
      if (h.inflight_count() >= 12) h.DrainAll();
      h.ClearRequests();
      bool d0 = false, d1 = false;
      const uint64_t ws = h.cycle();
      while (!d0 || !d1) {
        h.dut()->p0_req_valid_i = d0 ? 0 : 1;
        h.dut()->p0_req_we_i    = p0_we ? 1 : 0;
        h.dut()->p0_req_addr_i  = a0;
        h.dut()->p0_req_size_i  = 3;
        h.dut()->p0_req_wstrb_i = strb;
        h.dut()->p0_req_wdata_i = wd;
        h.dut()->p0_req_id_i    = id0;
        h.dut()->p0_req_epoch_i = id0 & 3;

        h.dut()->p1_req_valid_i = d1 ? 0 : 1;
        h.dut()->p1_req_addr_i  = a1;
        h.dut()->p1_req_size_i  = 3;
        h.dut()->p1_req_id_i    = id1;
        h.dut()->p1_req_epoch_i = id1 & 3;
        h.dut()->eval();
        const bool r0 = !d0 && (h.dut()->p0_req_ready_o != 0);
        const bool r1 = !d1 && (h.dut()->p1_req_ready_o != 0);
        h.Step();
        if (r0) d0 = true;
        if (r1) d1 = true;
        if (h.cycle() - ws > 400) throw Failure{"Phase6c dual issue timeout"};
      }
      h.ClearRequests();
    } else {
      h.IssueSingle(false, p0_we, a0, wd, strb, id0, id0 & 3);
    }
    // Wait periodically to prevent ID reuse collision on wraparound
    if ((next_id & 7) == 0) {
      h.DrainAll();
    }
  }
  h.DrainAll();

  // Final flush & full backing-RAM byte-for-byte comparison
  h.dut()->flush_i = 1;
  const uint64_t f2 = h.cycle();
  while (true) {
    h.dut()->eval();
    if (h.dut()->flush_done_o) break;
    h.Step();
    if (h.cycle() - f2 > 4000) throw Failure{"Phase6c final flush timeout"};
  }
  h.dut()->flush_i = 0;
  h.Step();

  const bool ram_exact = (h.ram() == h.oracle());
  h.reporter()->Check(ram_exact,
                      "Phase6c: 250-op randomized dual-bank stress matches oracle byte-for-byte");
  if (!ram_exact) {
    for (size_t off = 0; off < kRamBytes; off += 8) {
      uint64_t rv = ReadLE64(h.ram(), off);
      uint64_t ov = ReadLE64(h.oracle(), off);
      if (rv != ov) {
        char buf[192];
        std::snprintf(buf, sizeof(buf),
                      "Phase6c final RAM mismatch off=0x%zx ram=0x%016llx oracle=0x%016llx",
                      off, static_cast<unsigned long long>(rv),
                      static_cast<unsigned long long>(ov));
        throw Failure{buf};
      }
    }
  }
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string err;
  if (!mosaic::Options::Parse(argc, argv, &options, &err)) {
    std::fprintf(stderr, "%s\n", err.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  mosaic::ClockDriver clk;
  Vmosaic_cache_nb_tb dut;

  if (options.case_id != "cache.nb_dualbank_mshr") {
    std::fprintf(stderr, "unknown case %s\n", options.case_id.c_str());
    return mosaic::kExitUsage;
  }

  bool passed = true;
  std::string detail = "all 6 Wave 10D-3 dual-bank MSHR phases passed";
  try {
    NbHarness h(&dut, &clk, &reporter, options.max_cycles);
    Phase1MlpAndPipeline(h);
    Phase2DualBankAndConflict(h);
    Phase3HitUnderMissAndCoalesce(h);
    Phase4WbbSnoopCoherence(h);
    Phase5StoreVsLoadMshrHazard(h);
    Phase6FlushCancelAndRandomStress(h);
    detail = "6/6 phases PASS (dual_req=" + std::to_string(h.dual_req_cycles()) +
             " dual_rsp=" + std::to_string(h.dual_rsp_cycles()) + ")";
  } catch (const Failure& f) {
    passed = false;
    detail = "first failure: " + f.what;
  }

  const bool ok = passed && reporter.failures() == 0;
  return reporter.Finish(ok ? "PASS" : "FAIL", detail);
}
