// ============================================================================
// tb_late_alias_replay.cpp -- CASE=lsu.late_alias_replay, work package I-036.
//
// Verifies speculative memory disambiguation (spec_en_i = 1) and precise
// late-alias violation replay in mosaic_load_queue:
//   1. reset-state            cold state with replay/violation outputs clear
//   2. non-aliasing-late      late store resolving to a non-overlapping address
//                             triggers zero replays and completes in one issue
//   3. aliasing-inflight      late store resolving to an overlapping address
//                             while younger load is in flight triggers violation
//                             and replay, retiring the store's bytes
//   4. aliasing-post-rsp      late store resolving after younger load response
//                             is already buffered in LQ cancels handoff, rolls
//                             back byte tallies, replays and retires store bytes
//   5. partial-byte-alias     narrow late store aliasing upper bytes (not byte 0)
//                             of a wider younger load triggers replay and byte
//                             merge
//   6. supersede-snapshot     younger-older store resolving late onto a byte
//                             already forwarded from an older store triggers
//                             replay and forwards the younger-older store
//   7. loop-prevention        staggered late store resolutions throttle a
//                             replayed load to conservative disambiguation so
//                             each load replays at most once (bounded progress)
//   8. soak                   random stores, loads, late fills, squashes and
//                             back-pressure with spec_en_i = 1 compared against
//                             an independent program-order shadow oracle
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <limits>
#include <string>
#include <vector>

#include "sim_common.h"
#include "Vmosaic_load_queue_tb.h"

namespace {

struct Failure {
  std::string what;
};

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw Failure{where + ": " + detail};
}

void Require(bool condition, const std::string& where, const std::string& detail) {
  if (!condition) Fail(where, detail);
}

std::string Bool(bool value) { return value ? "1" : "0"; }
std::string Dec(uint64_t value) { return std::to_string(value); }
std::string U64(uint64_t value) { return mosaic::Hex(value, 16); }
std::string U32(uint32_t value) { return mosaic::Hex(value, 8); }

uint32_t SizeBytes(uint32_t size) {
  switch (size) {
    case 0: return 1;
    case 1: return 2;
    case 2: return 4;
    default: return 8;
  }
}

constexpr uint64_t kExcLoadMisaligned = 4;

struct Ident {
  uint32_t hart = 0;
  uint32_t rob_index = 0;
  uint32_t rob_gen = 0;
  uint32_t uop_index = 0;
};

struct SqEnt {
  uint32_t packed = 0;
  Ident id;
  uint64_t base = 0;
  uint64_t imm = 0;
  uint64_t data = 0;
  uint32_t size = 3;
  bool addr_valid = false;
  bool data_valid = false;
  bool authorised = false;
  uint64_t seq = 0;

  uint64_t addr() const { return base + imm; }
  uint64_t end() const { return addr() + SizeBytes(size); }
  bool Covers(uint64_t x) const { return x >= addr() && x < end(); }
};

struct LqEnt {
  uint32_t packed = 0;
  Ident id;
  uint64_t base = 0;
  uint64_t imm = 0;
  uint32_t size = 3;
  bool sign = false;
  bool fault = false;
  uint64_t seq = 0;
  uint32_t issues = 0;
  uint32_t replays = 0;

  uint64_t addr() const { return base + imm; }
  uint32_t bytes() const { return SizeBytes(size); }
};

struct Geom {
  uint32_t lq_entries = 0;
  uint32_t lq_entry_w = 0;
  uint32_t lq_cnt_w = 0;
  uint32_t lq_idx_w = 0;
  uint32_t sq_entries = 0;
  uint32_t sq_entry_w = 0;
  uint32_t sq_cnt_w = 0;
  uint32_t xlen = 0;
  uint32_t id_w = 0;
  uint32_t rob_index_w = 0;
  uint32_t rob_gen_w = 0;
  uint32_t rob_slots = 0;
  uint32_t rob_gens = 0;

  int lq_off_size = 0;
  int lq_off_signed = 3;
  int lq_off_imm = 4;
  int lq_off_base = 0;
  int lq_off_id = 0;
  int sq_off_data_valid = 0;
  int sq_off_addr_valid = 1;
  int sq_off_data = 2;
  int sq_off_size = 0;
  int sq_off_imm = 0;
  int sq_off_base = 0;
  int sq_off_id = 0;
};

void DeriveOffsets(Geom* g) {
  g->lq_off_base = g->lq_off_imm + int(g->xlen);
  g->lq_off_id = g->lq_off_base + int(g->xlen);
  g->sq_off_size = g->sq_off_data + int(g->xlen);
  g->sq_off_imm = g->sq_off_size + 3;
  g->sq_off_base = g->sq_off_imm + int(g->xlen);
  g->sq_off_id = g->sq_off_base + int(g->xlen);
}

template <std::size_t N>
std::vector<uint32_t> WordsOf(const VlWide<N>& value) {
  std::vector<uint32_t> out(N);
  for (std::size_t i = 0; i < N; i++) out[i] = value[i];
  return out;
}

uint64_t Bits(const std::vector<uint32_t>& w, int off, int width) {
  uint64_t value = 0;
  for (int b = 0; b < width; b++) {
    const int bit = off + b;
    value |= uint64_t((w[size_t(bit) / 32u] >> (uint32_t(bit) % 32u)) & 1u) << b;
  }
  return value;
}

SqEnt DecodeSq(const Geom& g, const std::vector<uint32_t>& w, int base) {
  SqEnt e;
  e.data_valid = Bits(w, base + g.sq_off_data_valid, 1) != 0;
  e.addr_valid = Bits(w, base + g.sq_off_addr_valid, 1) != 0;
  e.data = Bits(w, base + g.sq_off_data, int(g.xlen));
  e.size = uint32_t(Bits(w, base + g.sq_off_size, 3));
  e.imm = Bits(w, base + g.sq_off_imm, int(g.xlen));
  e.base = Bits(w, base + g.sq_off_base, int(g.xlen));
  e.packed = uint32_t(Bits(w, base + g.sq_off_id, int(g.id_w)));
  return e;
}

class Memory {
 public:
  static constexpr uint64_t kBase = 0x80000000ull;
  static constexpr uint64_t kBytes = 0x4000;

  Memory() : mem_(kBytes) { Reset(); }

  static uint8_t Pattern(uint64_t i) { return uint8_t((i * 0x9dull + 0x37ull) & 0xffull); }

  void Reset() {
    for (uint64_t i = 0; i < kBytes; i++) mem_[i] = Pattern(i);
    lq = Port();
    sq = Port();
  }

  bool InAccess(uint64_t addr, uint64_t n) const {
    return addr >= kBase && (addr - kBase) + n <= kBytes;
  }
  uint8_t Peek(uint64_t addr) const { return InAccess(addr, 1) ? mem_[addr - kBase] : 0; }
  void Poke(uint64_t addr, uint8_t v) {
    if (InAccess(addr, 1)) mem_[addr - kBase] = v;
  }
  uint64_t LaneRead(uint64_t addr) const {
    const uint64_t block = addr & ~7ull;
    uint64_t v = 0;
    for (int i = 0; i < 8; i++) v |= uint64_t(Peek(block + i)) << (8 * i);
    return v;
  }

  struct Port {
    bool pending = false;
    uint32_t delay = 0;
    bool fault = false;
    uint64_t rdata = 0;
    uint64_t accepted = 0;
    bool ReqReady(bool program_ready) const { return program_ready && !pending; }
    bool RspValid() const { return pending && delay == 0; }
  };

  struct EdgeResult {
    bool accepted = false;
    bool consumed = false;
  };

  EdgeResult Step(Port* p, uint32_t latency, bool mem_valid, bool program_ready, bool we,
                  uint64_t addr, uint64_t nbytes, uint64_t wdata, bool rsp_ready,
                  bool inject_fault) {
    EdgeResult r;
    if (!p->pending && mem_valid && program_ready) {
      r.accepted = true;
      p->accepted++;
      const bool bad = inject_fault || !InAccess(addr, nbytes);
      if (we) {
        for (uint64_t i = 0; i < nbytes; i++) {
          const uint32_t lane = uint32_t((addr + i) & 7u);
          Poke(addr + i, uint8_t(wdata >> (8 * lane)));
        }
      }
      p->pending = true;
      p->fault = bad;
      p->rdata = InAccess(addr, nbytes) ? LaneRead(addr) : 0;
      p->delay = latency;
      return r;
    }
    if (p->pending) {
      if (p->delay > 0) {
        p->delay--;
      } else if (p->RspValid() && rsp_ready) {
        p->pending = false;
        r.consumed = true;
      }
    }
    return r;
  }

  Port lq;
  Port sq;

 private:
  std::vector<uint8_t> mem_;
};

struct Stim {
  bool lq_alloc_valid = false;
  uint32_t lq_alloc_id = 0;
  uint64_t lq_alloc_seq = 0;
  uint64_t lq_alloc_base = 0;
  uint64_t lq_alloc_imm = 0;
  uint32_t lq_alloc_size = 3;
  bool lq_alloc_signed = false;
  bool lq_spec_en = true;
  bool lq_result_ready = true;
  bool lq_mem_req_ready = true;
  uint32_t lq_latency = 0;
  bool lq_mem_fault = false;

  bool sq_alloc_valid = false;
  uint32_t sq_alloc_id = 0;
  uint64_t sq_alloc_seq = 0;
  uint64_t sq_alloc_base = 0;
  uint64_t sq_alloc_imm = 0;
  uint32_t sq_alloc_size = 3;
  bool sq_alloc_addr_valid = false;
  uint64_t sq_alloc_data = 0;
  bool sq_alloc_data_valid = false;

  bool sq_fill_valid = false;
  uint32_t sq_fill_id = 0;
  uint64_t sq_fill_base = 0;
  uint64_t sq_fill_imm = 0;
  bool sq_fill_addr_valid = false;
  uint64_t sq_fill_data = 0;
  bool sq_fill_data_valid = false;

  bool sq_commit_valid = false;
  uint32_t sq_commit_id = 0;

  bool sq_squash_valid = false;
  bool sq_squash_all = false;
  uint32_t sq_squash_from = 0;
  uint32_t sq_squash_tail = 0;
  uint32_t sq_squash_gen = 0;

  bool sq_mem_req_ready = true;
  uint32_t sq_latency = 0;
  bool sq_mem_fault = false;
};

struct DutOut {
  bool lq_alloc_ready = false;
  bool lq_result_valid = false;
  uint32_t lq_result_id = 0;
  uint64_t lq_result_data = 0;
  uint64_t lq_result_cause = 0;
  uint64_t lq_result_tval = 0;
  bool lq_result_fault = false;
  uint32_t lq_result_fwd_mask = 0;

  bool lq_req_valid = false;
  uint32_t lq_req_id = 0;
  uint64_t lq_req_base = 0;
  uint64_t lq_req_imm = 0;
  uint32_t lq_req_size = 0;
  bool lq_req_signed = false;
  bool lq_ep_req_ready = false;
  bool lq_ep_rsp_valid = false;
  bool lq_rsp_ready = false;
  bool sq_ep_req_ready = false;

  bool lq_mem_req_valid = false;
  bool lq_mem_req_we = false;
  uint64_t lq_mem_req_addr = 0;
  uint32_t lq_mem_req_size = 0;
  uint32_t lq_mem_req_wstrb = 0;
  uint64_t lq_mem_req_wdata = 0;
  bool lq_mem_rsp_ready = false;

  bool sq_mem_req_valid = false;
  bool sq_mem_req_we = false;
  bool sq_mem_rsp_ready = false;
  uint64_t sq_mem_req_addr = 0;
  uint32_t sq_mem_req_size = 0;
  uint32_t sq_mem_req_wstrb = 0;
  uint64_t sq_mem_req_wdata = 0;
  bool sq_alloc_ready = false;
  bool sq_drain_req_valid = false;
  uint32_t sq_drain_req_id = 0;
  uint64_t sq_drain_req_base = 0;
  uint64_t sq_drain_req_imm = 0;
  uint32_t sq_drain_req_size = 0;
  uint64_t sq_drain_req_data = 0;

  uint32_t lq_count = 0;
  uint32_t lq_occ = 0;
  uint32_t lq_alloc_ctr = 0;
  uint32_t lq_issue_ctr = 0;
  uint32_t lq_rsp_ctr = 0;
  uint32_t lq_done_ctr = 0;
  uint32_t lq_blocked_ctr = 0;
  uint32_t lq_fwd_byte_ctr = 0;
  uint32_t lq_mem_byte_ctr = 0;
  uint32_t lq_fault_ctr = 0;
  uint32_t lq_query_mismatch_ctr = 0;
  uint32_t lq_replay_ctr = 0;
  bool lq_violation_valid = false;
  uint32_t lq_violation_id = 0;
  uint64_t lq_last_fault_cause = 0;
  uint64_t lq_last_fault_tval = 0;

  uint32_t sq_count = 0;
  uint32_t sq_auth_cnt = 0;
  uint32_t sq_occ = 0;
  uint32_t sq_entry_auth = 0;
  uint32_t sq_alloc_ctr = 0;
  uint32_t sq_fill_ctr = 0;
  uint32_t sq_commit_ctr = 0;
  uint32_t sq_drain_ctr = 0;
  uint32_t sq_squash_ctr = 0;
  std::vector<SqEnt> sq_entries;

  bool sq_fwd_valid = false;
  uint64_t sq_fwd_data = 0;
  bool sq_fwd_blocked = false;
  uint64_t sq_query_addr = 0;
  uint32_t sq_query_size = 0;

  bool sq_fill_hit = false;
  bool sq_commit_ok = false;
};

struct Expected {
  bool valid = false;
  uint32_t id = 0;
  uint64_t data = 0;
  uint32_t mask = 0;
  bool fault = false;
  uint64_t cause = 0;
  uint64_t tval = 0;
};

uint64_t Extend(uint64_t merged, uint32_t size, bool sign) {
  switch (size) {
    case 0:
      return sign ? uint64_t(int64_t(int8_t(uint8_t(merged)))) : uint64_t(uint8_t(merged));
    case 1:
      return sign ? uint64_t(int64_t(int16_t(uint16_t(merged)))) : uint64_t(uint16_t(merged));
    case 2:
      return sign ? uint64_t(int64_t(int32_t(uint32_t(merged)))) : uint64_t(uint32_t(merged));
    default:
      return merged;
  }
}

class Bench {
 public:
  Bench(Vmosaic_load_queue_tb* dut, mosaic::ClockDriver* clk, uint64_t max_cycles)
      : dut_(dut), clk_(clk), max_cycles_(max_cycles) {}

  uint64_t checks() const { return checks_; }
  uint64_t run_loads() const { return run_loads_; }
  uint64_t run_stores() const { return run_stores_; }
  uint64_t run_replays() const { return run_replays_; }
  uint64_t run_fwd_bytes() const { return run_fwd_bytes_; }
  uint64_t run_mem_bytes() const { return run_mem_bytes_; }

  void ReadGeometry() {
    Geom g;
    g.lq_entries = dut_->o_dut_lq_entries;
    g.lq_entry_w = dut_->o_dut_lq_entry_w;
    g.lq_cnt_w = dut_->o_dut_lq_cnt_w;
    g.lq_idx_w = dut_->o_dut_lq_idx_w;
    g.sq_entries = dut_->o_dut_sq_entries;
    g.sq_entry_w = dut_->o_dut_sq_entry_w;
    g.sq_cnt_w = dut_->o_dut_sq_cnt_w;
    g.xlen = dut_->o_dut_xlen;
    g.id_w = dut_->o_dut_id_w;
    g.rob_index_w = dut_->o_dut_rob_index_w;
    g.rob_gen_w = dut_->o_dut_rob_gen_w;
    Require(dut_->o_tb_lq_entries == g.lq_entries, "geometry", "wrapper LQ entries != DUT");
    Require(dut_->o_tb_sq_entries == g.sq_entries, "geometry", "wrapper SQ entries != DUT");
    Require(g.xlen == 64, "geometry", "XLEN is " + Dec(g.xlen));
    g.rob_slots = 1u << g.rob_index_w;
    g.rob_gens = 1u << g.rob_gen_w;
    DeriveOffsets(&g);
    g_ = g;
  }

  Ident MakeIdent(uint64_t seq) const {
    Ident id;
    id.hart = 0;
    id.rob_index = uint32_t(seq % g_.rob_slots);
    id.rob_gen = uint32_t(seq % g_.rob_gens);
    id.uop_index = 0;
    return id;
  }

  uint32_t PackId(const Ident& id) const {
    uint32_t v = id.uop_index & 7u;
    v |= (id.rob_gen & (g_.rob_gens - 1u)) << 3;
    v |= (id.rob_index & (g_.rob_slots - 1u)) << (3 + g_.rob_gen_w);
    v |= (id.hart & 1u) << (3 + g_.rob_gen_w + g_.rob_index_w);
    return v;
  }

  void Require(bool ok, const std::string& where, const std::string& detail) {
    checks_++;
    phase_checks_++;
    if (!ok) Fail("[" + phase_name_ + "] " + where, detail + " @ cycle " + Dec(cycle_));
  }

  void Phase(const std::string& name) {
    phase_name_ = name;
    phase_checks_ = 0;
    std::printf("PHASE %-24s start @cycle %llu\n", name.c_str(),
                static_cast<unsigned long long>(clk_->cycle()));
  }

  Stim DefaultStim() const {
    Stim s;
    s.lq_spec_en = spec_en_;
    s.lq_result_ready = lq_result_ready_;
    s.lq_mem_req_ready = lq_mem_ready_;
    s.lq_latency = lq_lat_;
    s.sq_mem_req_ready = sq_mem_ready_;
    s.sq_latency = sq_lat_;
    return s;
  }

  void Fresh() {
    shadow_lq_.clear();
    shadow_sq_.clear();
    inflight_ = false;
    inflight_load_ = LqEnt();
    expectations_.clear();
    retired_results_.clear();
    next_seq_ = 0;
    tallies_ = DutOut();
    mem_.Reset();
    exp_mem_.assign(Memory::kBytes, 0);
    for (uint64_t i = 0; i < Memory::kBytes; i++) exp_mem_[i] = Memory::Pattern(i);
    spec_en_ = true;
    lq_lat_ = 0;
    lq_result_ready_ = true;
    lq_mem_ready_ = true;
    sq_lat_ = 0;
    sq_mem_ready_ = true;
    violation_seen_cycles_ = 0;
    last_violation_id_ = 0;
    for (int i = 0; i < 2; i++) Cycle(Stim(), true);
    for (int i = 0; i < 4; i++) Cycle(DefaultStim(), false);
  }

  void EndPhase() {
    Cycle(DefaultStim(), false);
    Cycle(DefaultStim(), false);
    Require(shadow_lq_.empty(), "phase-end", "a load is still resident");
    Require(last_.lq_query_mismatch_ctr == 0, "phase-end",
            "the store queue forwarding query disagreed with its entry view");
    CheckMemory();
    run_loads_ += tallies_.lq_alloc_ctr;
    run_stores_ += tallies_.sq_alloc_ctr;
    run_replays_ += last_.lq_replay_ctr;
    run_fwd_bytes_ += last_.lq_fwd_byte_ctr;
    run_mem_bytes_ += last_.lq_mem_byte_ctr;
    std::printf("PHASE %-24s end   checks=%llu cycles=%llu loads=%u stores=%u "
                "replays=%u fwd_bytes=%u mem_bytes=%u\n",
                phase_name_.c_str(), static_cast<unsigned long long>(phase_checks_),
                static_cast<unsigned long long>(clk_->cycle()), tallies_.lq_alloc_ctr,
                tallies_.sq_alloc_ctr, last_.lq_replay_ctr, last_.lq_fwd_byte_ctr,
                last_.lq_mem_byte_ctr);
  }

  void CheckMemory() {
    for (uint64_t i = 0; i < Memory::kBytes; i++) {
      if (mem_.Peek(Memory::kBase + i) != exp_mem_[i]) {
        Require(false, "memory-bytes",
                "byte mismatch at 0x" + U64(Memory::kBase + i));
      }
    }
  }

  void RunIdle(int n) {
    for (int i = 0; i < n; i++) Cycle(DefaultStim(), false);
  }

  void Settle(int max_cycles) {
    for (int i = 0; i < max_cycles; i++) {
      Cycle(DefaultStim(), false);
      if (shadow_lq_.empty() && last_.lq_count == 0 && !last_.lq_result_valid && !inflight_) return;
    }
    Fail("settle", "the load queue did not settle within " + Dec(uint64_t(max_cycles)) +
                       " cycles");
  }

  SqEnt NewStore(uint64_t addr, uint64_t data, uint32_t size, bool addr_valid, bool data_valid) {
    SqEnt e;
    e.seq = next_seq_++;
    e.id = MakeIdent(e.seq);
    e.packed = PackId(e.id);
    e.base = addr;
    e.imm = 0;
    e.data = data;
    e.size = size;
    e.addr_valid = addr_valid;
    e.data_valid = data_valid;
    return e;
  }

  LqEnt NewLoad(uint64_t addr, uint32_t size, bool sign) {
    LqEnt e;
    e.seq = next_seq_++;
    e.id = MakeIdent(e.seq);
    e.packed = PackId(e.id);
    e.base = addr;
    e.imm = 0;
    e.size = size;
    e.sign = sign;
    e.fault = ((addr & (uint64_t(SizeBytes(size)) - 1u)) != 0);
    return e;
  }

  void AllocStore(const SqEnt& e) {
    for (int guard = 0; guard < 4 * int(g_.sq_entries) + 8; guard++) {
      Stim s = DefaultStim();
      s.sq_alloc_valid = true;
      s.sq_alloc_id = e.packed;
      s.sq_alloc_seq = e.seq;
      s.sq_alloc_base = e.base;
      s.sq_alloc_imm = e.imm;
      s.sq_alloc_size = e.size;
      s.sq_alloc_addr_valid = e.addr_valid;
      s.sq_alloc_data = e.data;
      s.sq_alloc_data_valid = e.data_valid;
      Cycle(s, false);
      if (last_.sq_alloc_ready) return;
    }
    Fail("alloc-store", "the store queue refused for too long");
  }

  void FillStore(uint32_t packed, bool addr_valid, uint64_t base, uint64_t imm, bool data_valid,
                 uint64_t data) {
    Stim s = DefaultStim();
    s.sq_fill_valid = true;
    s.sq_fill_id = packed;
    s.sq_fill_base = base;
    s.sq_fill_imm = imm;
    s.sq_fill_addr_valid = addr_valid;
    s.sq_fill_data = data;
    s.sq_fill_data_valid = data_valid;
    Cycle(s, false);
  }

  void CommitStore(uint32_t packed) {
    Stim s = DefaultStim();
    s.sq_commit_valid = true;
    s.sq_commit_id = packed;
    Cycle(s, false);
  }

  void SquashFrom(uint32_t from_idx, uint32_t tail_idx, uint32_t gen) {
    Stim s = DefaultStim();
    s.sq_squash_valid = true;
    s.sq_squash_all = false;
    s.sq_squash_from = from_idx;
    s.sq_squash_tail = tail_idx;
    s.sq_squash_gen = gen;
    Cycle(s, false);
  }

  void SquashAll(uint32_t gen) {
    Stim s = DefaultStim();
    s.sq_squash_valid = true;
    s.sq_squash_all = true;
    s.sq_squash_gen = gen;
    Cycle(s, false);
  }

  void OfferLoad(const LqEnt& e) {
    for (int guard = 0; guard < 4 * int(g_.lq_entries) + 8; guard++) {
      Stim s = DefaultStim();
      s.lq_alloc_valid = true;
      s.lq_alloc_id = e.packed;
      s.lq_alloc_seq = e.seq;
      s.lq_alloc_base = e.base;
      s.lq_alloc_imm = e.imm;
      s.lq_alloc_size = e.size;
      s.lq_alloc_signed = e.sign;
      Cycle(s, false);
      if (last_.lq_alloc_ready) return;
    }
    Fail("offer-load", "the load queue refused for too long");
  }

  Expected ExpectedFor(const LqEnt& l) const {
    Expected r;
    r.valid = true;
    r.id = l.packed;
    if (l.fault) {
      r.fault = true;
      r.cause = kExcLoadMisaligned;
      r.tval = l.addr();
      r.mask = 0;
      return r;
    }
    uint64_t merged = 0;
    uint32_t mask = 0;
    for (uint32_t i = 0; i < l.bytes(); i++) {
      const uint64_t x = l.addr() + i;
      int src = -1;
      for (size_t j = 0; j < shadow_sq_.size(); j++) {
        const SqEnt& s = shadow_sq_[j];
        if (s.seq < l.seq && s.addr_valid && s.data_valid && s.Covers(x)) src = int(j);
      }
      uint8_t byte = 0;
      if (src >= 0) {
        const SqEnt& s = shadow_sq_[size_t(src)];
        byte = uint8_t(s.data >> (8 * (x - s.addr())));
        mask |= 1u << i;
      } else {
        byte = exp_mem_[x - Memory::kBase];
      }
      merged |= uint64_t(byte) << (8 * i);
    }
    r.data = Extend(merged, l.size, l.sign);
    r.mask = mask;
    return r;
  }

  bool HasOlderUnresolvedStore(const LqEnt& l) const {
    for (const SqEnt& s : shadow_sq_) {
      if (s.seq < l.seq && !s.addr_valid) return true;
    }
    for (uint32_t i = 0; i < l.bytes(); i++) {
      const uint64_t x = l.addr() + i;
      int governing = -1;
      for (size_t j = 0; j < shadow_sq_.size(); j++) {
        const SqEnt& s = shadow_sq_[j];
        if (s.seq < l.seq && s.addr_valid && s.Covers(x)) governing = int(j);
      }
      if (governing >= 0 && !shadow_sq_[size_t(governing)].data_valid) return true;
    }
    return false;
  }

  void Cycle(const Stim& s, bool rst) {
    cycle_ = clk_->cycle();
    Require(clk_->cycle() <= max_cycles_, "cycle-budget", "the run exceeded --max-cycles");

    dut_->rst = rst ? 1 : 0;
    dut_->lq_alloc_valid = s.lq_alloc_valid ? 1 : 0;
    dut_->lq_alloc_id = s.lq_alloc_id;
    dut_->lq_alloc_base = s.lq_alloc_base;
    dut_->lq_alloc_imm = s.lq_alloc_imm;
    dut_->lq_alloc_size = s.lq_alloc_size;
    dut_->lq_alloc_signed = s.lq_alloc_signed ? 1 : 0;
    dut_->lq_spec_en = s.lq_spec_en ? 1 : 0;
    dut_->lq_result_ready = s.lq_result_ready ? 1 : 0;

    dut_->sq_alloc_valid = s.sq_alloc_valid ? 1 : 0;
    dut_->sq_alloc_id = s.sq_alloc_id;
    dut_->sq_alloc_base = s.sq_alloc_base;
    dut_->sq_alloc_imm = s.sq_alloc_imm;
    dut_->sq_alloc_size = s.sq_alloc_size;
    dut_->sq_alloc_addr_valid = s.sq_alloc_addr_valid ? 1 : 0;
    dut_->sq_alloc_data = s.sq_alloc_data;
    dut_->sq_alloc_data_valid = s.sq_alloc_data_valid ? 1 : 0;

    dut_->sq_fill_valid = s.sq_fill_valid ? 1 : 0;
    dut_->sq_fill_id = s.sq_fill_id;
    dut_->sq_fill_base = s.sq_fill_base;
    dut_->sq_fill_imm = s.sq_fill_imm;
    dut_->sq_fill_addr_valid = s.sq_fill_addr_valid ? 1 : 0;
    dut_->sq_fill_data = s.sq_fill_data;
    dut_->sq_fill_data_valid = s.sq_fill_data_valid ? 1 : 0;

    dut_->sq_commit_valid = s.sq_commit_valid ? 1 : 0;
    dut_->sq_commit_id = s.sq_commit_id;
    dut_->sq_squash_valid = s.sq_squash_valid ? 1 : 0;
    dut_->sq_squash_all = s.sq_squash_all ? 1 : 0;
    dut_->sq_squash_from = s.sq_squash_from;
    dut_->sq_squash_tail = s.sq_squash_tail;
    dut_->sq_squash_gen = s.sq_squash_gen;

    dut_->lq_mem_req_ready = mem_.lq.ReqReady(s.lq_mem_req_ready) ? 1 : 0;
    dut_->lq_mem_rsp_valid = mem_.lq.RspValid() ? 1 : 0;
    dut_->lq_mem_rsp_rdata = mem_.lq.rdata;
    dut_->lq_mem_rsp_fault = mem_.lq.fault ? 1 : 0;

    dut_->sq_mem_req_ready = mem_.sq.ReqReady(s.sq_mem_req_ready) ? 1 : 0;
    dut_->sq_mem_rsp_valid = mem_.sq.RspValid() ? 1 : 0;
    dut_->sq_mem_rsp_rdata = mem_.sq.rdata;
    dut_->sq_mem_rsp_fault = mem_.sq.fault ? 1 : 0;

    dut_->clk = 0;
    dut_->eval();
    last_ = Read();

    if (rst) {
      CommitEdge(s, true);
      dut_->clk = 1;
      dut_->eval();
      dut_->clk = 0;
      dut_->eval();
      clk_->Tick();
      return;
    }

    CheckCycle(last_);
    CommitEdge(s, false);

    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();
    clk_->Tick();
    cycle_ = clk_->cycle();
  }

 private:
  DutOut Read() {
    DutOut o;
    o.lq_alloc_ready = dut_->lq_alloc_ready != 0;
    o.lq_result_valid = dut_->lq_result_valid != 0;
    o.lq_result_id = dut_->lq_result_id;
    o.lq_result_data = dut_->lq_result_data;
    o.lq_result_cause = dut_->lq_result_cause;
    o.lq_result_tval = dut_->lq_result_tval;
    o.lq_result_fault = dut_->lq_result_fault != 0;
    o.lq_result_fwd_mask = dut_->lq_result_fwd_mask;

    o.lq_req_valid = dut_->o_lq_req_valid != 0;
    o.lq_req_id = dut_->o_lq_req_id;
    o.lq_req_base = dut_->o_lq_req_base;
    o.lq_req_imm = dut_->o_lq_req_imm;
    o.lq_req_size = dut_->o_lq_req_size;
    o.lq_req_signed = dut_->o_lq_req_signed != 0;
    o.lq_ep_req_ready = dut_->o_lq_ep_req_ready != 0;
    o.lq_ep_rsp_valid = dut_->o_lq_ep_rsp_valid != 0;
    o.lq_rsp_ready = dut_->o_lq_rsp_ready != 0;
    o.sq_ep_req_ready = dut_->o_sq_ep_req_ready != 0;

    o.lq_mem_req_valid = dut_->lq_mem_req_valid != 0;
    o.lq_mem_req_we = dut_->lq_mem_req_we != 0;
    o.lq_mem_req_addr = dut_->lq_mem_req_addr;
    o.lq_mem_req_size = dut_->lq_mem_req_size;
    o.lq_mem_req_wstrb = dut_->lq_mem_req_wstrb;
    o.lq_mem_req_wdata = dut_->lq_mem_req_wdata;
    o.lq_mem_rsp_ready = dut_->lq_mem_rsp_ready != 0;

    o.sq_mem_req_valid = dut_->sq_mem_req_valid != 0;
    o.sq_mem_req_we = dut_->sq_mem_req_we != 0;
    o.sq_mem_rsp_ready = dut_->sq_mem_rsp_ready != 0;
    o.sq_mem_req_addr = dut_->sq_mem_req_addr;
    o.sq_mem_req_size = dut_->sq_mem_req_size;
    o.sq_mem_req_wstrb = dut_->sq_mem_req_wstrb;
    o.sq_mem_req_wdata = dut_->sq_mem_req_wdata;
    o.sq_alloc_ready = dut_->sq_alloc_ready != 0;
    o.sq_drain_req_valid = dut_->sq_drain_req_valid != 0;
    o.sq_drain_req_id = dut_->sq_drain_req_id;
    o.sq_drain_req_base = dut_->sq_drain_req_base;
    o.sq_drain_req_imm = dut_->sq_drain_req_imm;
    o.sq_drain_req_size = dut_->sq_drain_req_size;
    o.sq_drain_req_data = dut_->sq_drain_req_data;

    o.lq_count = dut_->o_lq_count;
    o.lq_occ = dut_->o_lq_occ;
    o.lq_alloc_ctr = dut_->o_lq_alloc_ctr;
    o.lq_issue_ctr = dut_->o_lq_issue_ctr;
    o.lq_rsp_ctr = dut_->o_lq_rsp_ctr;
    o.lq_done_ctr = dut_->o_lq_done_ctr;
    o.lq_blocked_ctr = dut_->o_lq_blocked_ctr;
    o.lq_fwd_byte_ctr = dut_->o_lq_fwd_byte_ctr;
    o.lq_mem_byte_ctr = dut_->o_lq_mem_byte_ctr;
    o.lq_fault_ctr = dut_->o_lq_fault_ctr;
    o.lq_query_mismatch_ctr = dut_->o_lq_query_mismatch_ctr;
    o.lq_replay_ctr = dut_->o_lq_replay_ctr;
    o.lq_violation_valid = dut_->o_lq_violation_valid != 0;
    o.lq_violation_id = dut_->o_lq_violation_id;
    o.lq_last_fault_cause = dut_->o_lq_last_fault_cause;
    o.lq_last_fault_tval = dut_->o_lq_last_fault_tval;

    o.sq_count = dut_->o_sq_count;
    o.sq_auth_cnt = dut_->o_sq_auth_cnt;
    o.sq_occ = dut_->o_sq_occ;
    o.sq_entry_auth = dut_->o_sq_entry_authorised;
    o.sq_alloc_ctr = dut_->o_sq_alloc_ctr;
    o.sq_fill_ctr = dut_->o_sq_fill_ctr;
    o.sq_commit_ctr = dut_->o_sq_commit_ctr;
    o.sq_drain_ctr = dut_->o_sq_drain_ctr;
    o.sq_squash_ctr = dut_->o_sq_squash_ctr;
    o.sq_fill_hit = dut_->sq_fill_hit != 0;
    o.sq_commit_ok = dut_->sq_commit_ok != 0;

    const std::vector<uint32_t> sqw = WordsOf(dut_->o_sq_entry_pay);
    o.sq_entries.clear();
    for (uint32_t i = 0; i < g_.sq_entries; i++) {
      o.sq_entries.push_back(DecodeSq(g_, sqw, int(i) * int(g_.sq_entry_w)));
    }

    o.sq_fwd_valid = dut_->o_sq_fwd_valid != 0;
    o.sq_fwd_data = dut_->o_sq_fwd_data;
    o.sq_fwd_blocked = dut_->o_sq_fwd_blocked != 0;
    o.sq_query_addr = dut_->o_sq_query_addr;
    o.sq_query_size = dut_->o_sq_query_size;
    return o;
  }

  void CheckCycle(const DutOut& o) {
    if (o.lq_violation_valid) {
      violation_seen_cycles_++;
      last_violation_id_ = o.lq_violation_id;
    }

    // Every presented load result must wait until older stores have resolved
    // and must match the true program-order store/memory state.
    if (o.lq_result_valid) {
      Require(!shadow_lq_.empty(), "lq-result-owner", "a result was presented with an empty shadow");
      const LqEnt& head = shadow_lq_.front();
      Require(o.lq_result_id == head.packed, "lq-result-id",
              "result id " + U32(o.lq_result_id) + ", expected " + U32(head.packed));
      Require(!HasOlderUnresolvedStore(head), "lq-result-unresolved",
              "load result handed off while an older store was still unresolved");
      const Expected e = ExpectedFor(head);
      Require(o.lq_result_fwd_mask == e.mask, "lq-result-mask",
              "forward mask " + U32(o.lq_result_fwd_mask) + ", expected " + U32(e.mask));
      if (e.fault) {
        Require(o.lq_result_fault, "lq-result-fault", "expected a trapping load");
        Require(o.lq_result_cause == e.cause, "lq-result-cause", "wrong fault cause");
      } else {
        Require(!o.lq_result_fault, "lq-result-fault", "unexpected load fault");
        Require(o.lq_result_data == e.data, "lq-result-data",
                "stale or wrong load data 0x" + U64(o.lq_result_data) + ", expected 0x" +
                    U64(e.data));
      }
    }

    Require(o.sq_count == shadow_sq_.size(), "sq-count",
            "count " + Dec(o.sq_count) + ", model " + Dec(shadow_sq_.size()));
    Require(o.lq_query_mismatch_ctr == 0, "lq-query-cross-check",
            "the load queue query cross-check fired");
  }

  void StepMemoryPorts(bool rst, const Stim& s) {
    if (!bus_gate_.MayDeliver(rst)) return;
    const bool lq_accept =
        bus_gate_.MayAccept(rst, last_.lq_mem_req_valid && s.lq_mem_req_ready);
    const bool sq_accept =
        bus_gate_.MayAccept(rst, last_.sq_mem_req_valid && s.sq_mem_req_ready);
    mem_.Step(&mem_.lq, s.lq_latency, lq_accept, s.lq_mem_req_ready,
              last_.lq_mem_req_we, last_.lq_mem_req_addr, SizeBytes(last_.lq_mem_req_size),
              last_.lq_mem_req_wdata, last_.lq_mem_rsp_ready, s.lq_mem_fault);
    mem_.Step(&mem_.sq, s.sq_latency, sq_accept, s.sq_mem_req_ready,
              last_.sq_mem_req_we, last_.sq_mem_req_addr, SizeBytes(last_.sq_mem_req_size),
              last_.sq_mem_req_wdata, last_.sq_mem_rsp_ready, s.sq_mem_fault);
  }

  void CommitEdge(const Stim& s, bool rst) {
    if (rst) {
      shadow_lq_.clear();
      shadow_sq_.clear();
      inflight_ = false;
      expectations_.clear();
      retired_results_.clear();
      tallies_ = DutOut();
      StepMemoryPorts(rst, s);
      return;
    }

    StepMemoryPorts(rst, s);

    const bool rsp_now = last_.lq_ep_rsp_valid && last_.lq_rsp_ready;
    const bool complete = rsp_now && inflight_;
    const bool issue = last_.lq_req_valid && last_.lq_ep_req_ready;
    const bool result_taken = last_.lq_result_valid && s.lq_result_ready;

    if (last_.lq_violation_valid) {
      bool found_viol = false;
      for (LqEnt& load : shadow_lq_) {
        if (load.packed == last_.lq_violation_id) found_viol = true;
        if (found_viol && load.issues > 0) {
          load.replays++;
          Require(load.replays <= 1, "bounded-replay",
                  "load " + U32(load.packed) + " replayed more than once (" + Dec(load.replays) +
                      ")");
        }
      }
    }

    if (result_taken) {
      Require(!shadow_lq_.empty(), "result-owner", "no live result owner");
      Expected r;
      r.valid = true;
      r.id = last_.lq_result_id;
      r.data = last_.lq_result_data;
      r.mask = last_.lq_result_fwd_mask;
      r.fault = last_.lq_result_fault;
      r.cause = last_.lq_result_cause;
      r.tval = last_.lq_result_tval;
      retired_results_.push_back(r);
      shadow_lq_.erase(shadow_lq_.begin());
      tallies_.lq_done_ctr++;
    }
    if (issue) {
      auto owner = std::find_if(shadow_lq_.begin(), shadow_lq_.end(),
                                [&](const LqEnt& load) { return load.packed == last_.lq_req_id; });
      Require(owner != shadow_lq_.end(), "load-issue-owner", "missing load owner");
      owner->issues++;
      Require(owner->issues <= 2, "bounded-issue",
              "load " + U32(owner->packed) + " issued more than twice (" + Dec(owner->issues) +
                  ")");
      inflight_ = true;
      inflight_load_ = *owner;
    }
    if (complete) inflight_ = false;

    if (s.lq_alloc_valid && last_.lq_alloc_ready) {
      LqEnt e;
      e.packed = s.lq_alloc_id;
      e.seq = s.lq_alloc_seq;
      e.id = MakeIdent(e.seq);
      e.base = s.lq_alloc_base;
      e.imm = s.lq_alloc_imm;
      e.size = s.lq_alloc_size;
      e.sign = s.lq_alloc_signed;
      e.fault = ((e.base & (uint64_t(SizeBytes(e.size)) - 1u)) != 0);
      shadow_lq_.push_back(e);
      tallies_.lq_alloc_ctr++;
    }

    std::vector<SqEnt> filled = shadow_sq_;
    if (last_.sq_fill_hit) {
      for (size_t i = 0; i < filled.size(); i++) {
        if (filled[i].packed == s.sq_fill_id) {
          if (s.sq_fill_addr_valid) {
            filled[i].base = s.sq_fill_base;
            filled[i].imm = s.sq_fill_imm;
          }
          if (s.sq_fill_data_valid) filled[i].data = s.sq_fill_data;
          filled[i].addr_valid = filled[i].addr_valid || s.sq_fill_addr_valid;
          filled[i].data_valid = filled[i].data_valid || s.sq_fill_data_valid;
          break;
        }
      }
    }

    if (last_.sq_commit_ok && !filled.empty()) {
      filled[0].authorised = true;
      tallies_.sq_commit_ctr++;
    }

    std::vector<bool> drop(filled.size(), false);
    if (s.sq_squash_valid) {
      for (size_t i = 0; i < filled.size(); i++) {
        bool region = s.sq_squash_all;
        if (!region) {
          region = (filled[i].id.rob_gen == s.sq_squash_gen) &&
                   (((filled[i].id.rob_index - s.sq_squash_from) & (g_.rob_slots - 1u)) <
                    ((s.sq_squash_tail - s.sq_squash_from) & (g_.rob_slots - 1u)));
        }
        if (region && !filled[i].authorised) drop[i] = true;
      }
    }

    const bool drain_accept = last_.sq_drain_req_valid && last_.sq_ep_req_ready;
    std::vector<SqEnt> next_sq;
    for (size_t i = 0; i < filled.size(); i++) {
      if (drop[i]) {
        tallies_.sq_squash_ctr++;
        continue;
      }
      if (drain_accept && i == 0) {
        ExpectedWrite(filled[i]);
        tallies_.sq_drain_ctr++;
        continue;
      }
      next_sq.push_back(filled[i]);
    }
    if (s.sq_alloc_valid && last_.sq_alloc_ready) {
      SqEnt e;
      e.packed = s.sq_alloc_id;
      e.seq = s.sq_alloc_seq;
      e.id = MakeIdent(e.seq);
      e.base = s.sq_alloc_base;
      e.imm = s.sq_alloc_imm;
      e.data = s.sq_alloc_data;
      e.size = s.sq_alloc_size;
      e.addr_valid = s.sq_alloc_addr_valid;
      e.data_valid = s.sq_alloc_data_valid;
      e.authorised = false;
      next_sq.push_back(e);
      tallies_.sq_alloc_ctr++;
    }
    shadow_sq_ = next_sq;
  }

  void ExpectedWrite(const SqEnt& e) {
    if (!e.addr_valid || !e.data_valid) return;
    const uint32_t n = SizeBytes(e.size);
    for (uint32_t i = 0; i < n; i++) {
      const uint64_t a = e.addr() + i;
      if (a < Memory::kBase || (a - Memory::kBase) >= Memory::kBytes) continue;
      exp_mem_[a - Memory::kBase] = uint8_t(e.data >> (8 * i));
    }
  }

  Vmosaic_load_queue_tb* dut_;
  mosaic::ClockDriver* clk_;
  uint64_t max_cycles_;
  Geom g_;
  Memory mem_;
  mosaic::BusResetGate bus_gate_;
  std::vector<uint8_t> exp_mem_;

  std::vector<LqEnt> shadow_lq_;
  std::vector<SqEnt> shadow_sq_;
  bool inflight_ = false;
  LqEnt inflight_load_;
  std::vector<Expected> expectations_;
  std::vector<Expected> retired_results_;
  uint64_t next_seq_ = 0;

  DutOut last_;
  DutOut tallies_;
  std::string phase_name_;
  uint64_t checks_ = 0;
  uint64_t phase_checks_ = 0;
  uint64_t cycle_ = 0;

  bool spec_en_ = true;
  uint32_t lq_lat_ = 0;
  bool lq_result_ready_ = true;
  bool lq_mem_ready_ = true;
  uint32_t sq_lat_ = 0;
  bool sq_mem_ready_ = true;
  uint64_t violation_seen_cycles_ = 0;
  uint32_t last_violation_id_ = 0;

  uint64_t run_loads_ = 0, run_stores_ = 0, run_replays_ = 0;
  uint64_t run_fwd_bytes_ = 0, run_mem_bytes_ = 0;

 public:
  // 1. Cold state check.
  void PhaseResetState() {
    Phase("reset-state");
    Fresh();
    Require(last_.lq_count == 0 && last_.lq_occ == 0, "reset", "the load queue is not empty");
    Require(last_.lq_replay_ctr == 0 && !last_.lq_violation_valid, "reset",
            "replay counter or violation valid non-zero after reset");
    EndPhase();
  }

  // 2. Non-aliasing late store address does not trigger unnecessary replay.
  void PhaseNonAliasingLateStore() {
    Phase("non-aliasing-late");
    Fresh();
    const uint64_t kLoadAddr = Memory::kBase + 0x100;
    const uint64_t kStoreAddr = Memory::kBase + 0x140;
    const uint64_t kStoreData = 0x1122334455667788ull;

    SqEnt s = NewStore(0, kStoreData, 3, /*addr_valid=*/false, /*data_valid=*/true);
    AllocStore(s);
    lq_lat_ = 4;
    LqEnt l = NewLoad(kLoadAddr, 3, false);
    OfferLoad(l);
    RunIdle(3);  // 2-stage L0->L1 LQ issue pipeline
    // Load must have speculatively bypassed the older unresolved store.
    Require(last_.lq_issue_ctr == 1, "spec-bypass",
            "load did not speculatively bypass older unknown-address store");
    // Now resolve the older store to a non-aliasing address while the load is in flight.
    FillStore(s.packed, /*addr_valid=*/true, kStoreAddr, 0, /*data_valid=*/false, 0);
    Settle(1024);
    lq_lat_ = 0;

    Require(last_.lq_replay_ctr == 0 && violation_seen_cycles_ == 0, "non-aliasing-no-replay",
            "non-aliasing late store triggered an unnecessary replay (replays=" +
                Dec(last_.lq_replay_ctr) + ")");
    Require(last_.lq_issue_ctr == 1, "non-aliasing-single-issue",
            "non-aliasing load issued more than once (" + Dec(last_.lq_issue_ctr) + ")");
    Require(last_.lq_mem_byte_ctr == 8 && last_.lq_fwd_byte_ctr == 0, "non-aliasing-bytes",
            "non-aliasing load did not read all 8 bytes from memory");
    SquashAll(0);
    EndPhase();
  }

  // 3. Store with late address aliases an in-flight younger load -> violation & replay.
  void PhaseAliasingInflightReplay() {
    Phase("aliasing-inflight");
    Fresh();
    const uint64_t kAddr = Memory::kBase + 0x200;
    const uint64_t kData = 0xfedcba9876543210ull;

    SqEnt s = NewStore(0, kData, 3, /*addr_valid=*/false, /*data_valid=*/true);
    AllocStore(s);
    lq_lat_ = 6;
    LqEnt l = NewLoad(kAddr, 3, false);
    OfferLoad(l);
    RunIdle(3);  // 2-stage L0->L1 LQ issue pipeline
    Require(last_.lq_issue_ctr == 1, "aliasing-inflight-spec",
            "younger load did not issue speculatively");

    // Older store resolves to the same address while the load is in flight.
    FillStore(s.packed, /*addr_valid=*/true, kAddr, 0, /*data_valid=*/false, 0);
    Settle(1024);
    lq_lat_ = 0;

    Require(violation_seen_cycles_ == 1 && last_violation_id_ == l.packed,
            "aliasing-inflight-violation",
            "expected exactly one violation pulse naming the younger load");
    Require(last_.lq_replay_ctr == 1, "aliasing-inflight-replay-ctr",
            "replay counter did not increment to 1 (got " + Dec(last_.lq_replay_ctr) + ")");
    Require(last_.lq_issue_ctr == 2, "aliasing-inflight-reissue",
            "replayed load did not re-issue (issue_ctr=" + Dec(last_.lq_issue_ctr) + ")");
    Require(last_.lq_result_data == kData && last_.lq_result_fwd_mask == 0xff,
            "aliasing-inflight-data",
            "retired load value 0x" + U64(last_.lq_result_data) + " != store data 0x" + U64(kData));
    Require(last_.lq_fwd_byte_ctr == 8 && last_.lq_mem_byte_ctr == 0, "aliasing-inflight-bytes",
            "byte tallies did not reflect the replayed forward (fwd=" + Dec(last_.lq_fwd_byte_ctr) +
                ", mem=" + Dec(last_.lq_mem_byte_ctr) + ")");
    SquashAll(0);
    EndPhase();
  }

  // 4. Store with late address aliases a younger load whose memory response is already buffered.
  void PhaseAliasingPostResponseReplay() {
    Phase("aliasing-post-rsp");
    Fresh();
    const uint64_t kAddr = Memory::kBase + 0x300;
    const uint64_t kData = 0xdeadbeefcafef00dull;

    // Hold result_ready low after an initial completed load so the second load
    // completes its memory request (done == 1) and sits in ent_q[0] waiting for handoff.
    LqEnt blocker = NewLoad(kAddr + 0x80, 3, false);
    OfferLoad(blocker);
    Settle(1024);

    // Keep result_q occupied by offering a dummy load with result_ready = false.
    lq_result_ready_ = false;
    LqEnt hold = NewLoad(kAddr + 0x88, 3, false);
    OfferLoad(hold);
    RunIdle(8);
    Require(last_.lq_result_valid, "post-rsp-setup", "holding result not valid");

    // Now allocate an unresolved older store S and younger load L to kAddr.
    SqEnt s = NewStore(0, kData, 3, /*addr_valid=*/false, /*data_valid=*/true);
    AllocStore(s);
    LqEnt l = NewLoad(kAddr, 3, false);
    OfferLoad(l);
    RunIdle(8);
    // L has now issued and received its memory response (done == 1 inside ent_q[0]),
    // waiting because result_q is held by `hold`!
    Require(last_.lq_issue_ctr == 3 && last_.lq_rsp_ctr == 3, "post-rsp-buffered",
            "younger load did not complete into LQ buffer before store resolution");

    // Resolve S's address to kAddr while L is already done == 1 in ent_q[0].
    FillStore(s.packed, /*addr_valid=*/true, kAddr, 0, /*data_valid=*/false, 0);
    lq_result_ready_ = true;
    Settle(1024);

    Require(last_.lq_replay_ctr == 1, "post-rsp-replay-ctr",
            "replay counter did not increment to 1 (got " + Dec(last_.lq_replay_ctr) + ")");
    Require(last_.lq_issue_ctr == 4, "post-rsp-reissue",
            "post-response load did not re-issue");
    Require(last_.lq_result_data == kData && last_.lq_result_fwd_mask == 0xff,
            "post-rsp-data",
            "post-response load retired stale bytes 0x" + U64(last_.lq_result_data));
    // blocker (8 mem) + hold (8 mem) + l (8 fwd, 0 mem after rollback) => fwd=8, mem=16.
    Require(last_.lq_fwd_byte_ctr == 8 && last_.lq_mem_byte_ctr == 16, "post-rsp-byte-rollback",
            "discarded post-response completion polluted byte counters (fwd=" +
                Dec(last_.lq_fwd_byte_ctr) + ", mem=" + Dec(last_.lq_mem_byte_ctr) + ")");
    SquashAll(0);
    EndPhase();
  }

  // 5. Narrow late store aliasing upper bytes (not byte 0) of a wider load.
  void PhasePartialByteLateAlias() {
    Phase("partial-byte-alias");
    Fresh();
    const uint64_t kAddr = Memory::kBase + 0x400;
    const uint64_t kHalfData = 0xabcdull;

    // 2-byte store with unknown address.
    SqEnt s = NewStore(0, kHalfData, 1, /*addr_valid=*/false, /*data_valid=*/true);
    AllocStore(s);
    lq_lat_ = 5;
    LqEnt l = NewLoad(kAddr, 3, false);  // 8-byte load at kAddr
    OfferLoad(l);
    RunIdle(3);  // 2-stage L0->L1 LQ issue pipeline
    // Resolve 2-byte store to kAddr + 6 (bytes 6 and 7 of the 8-byte load).
    FillStore(s.packed, /*addr_valid=*/true, kAddr + 6, 0, /*data_valid=*/false, 0);
    Settle(1024);
    lq_lat_ = 0;

    Require(last_.lq_replay_ctr == 1, "partial-byte-replay-ctr",
            "partial-byte late alias did not trigger replay");
    Require(last_.lq_result_fwd_mask == 0xc0, "partial-byte-mask",
            "expected forward mask 0xc0, got 0x" + U32(last_.lq_result_fwd_mask));
    Require(last_.lq_fwd_byte_ctr == 2 && last_.lq_mem_byte_ctr == 6, "partial-byte-counts",
            "expected 2 forwarded and 6 memory bytes");
    SquashAll(0);
    EndPhase();
  }

  // 6. Younger-older store resolves late onto a byte already forwarded from an older store.
  void PhaseSupersedeSnapshot() {
    Phase("supersede-snapshot");
    Fresh();
    const uint64_t kAddr = Memory::kBase + 0x500;
    const uint64_t kOldData = 0x1111111111111111ull;
    const uint64_t kNewData = 0x2222222222222222ull;

    SqEnt s0 = NewStore(kAddr, kOldData, 3, /*addr_valid=*/true, /*data_valid=*/true);
    SqEnt s1 = NewStore(0, kNewData, 3, /*addr_valid=*/false, /*data_valid=*/true);
    AllocStore(s0);
    AllocStore(s1);

    lq_lat_ = 5;
    LqEnt l = NewLoad(kAddr, 3, false);
    OfferLoad(l);
    RunIdle(3);  // 2-stage L0->L1 LQ issue pipeline
    // L initially forwarded kOldData from s0 while s1 had addr_valid=0.
    // Now s1 (younger than s0, older than L) resolves to kAddr.
    FillStore(s1.packed, /*addr_valid=*/true, kAddr, 0, /*data_valid=*/false, 0);
    Settle(1024);
    lq_lat_ = 0;

    Require(last_.lq_replay_ctr == 1, "supersede-replay-ctr",
            "late younger-older store did not trigger replay");
    Require(last_.lq_result_data == kNewData, "supersede-data",
            "expected younger-older store data 0x" + U64(kNewData) + ", got 0x" +
                U64(last_.lq_result_data));
    SquashAll(0);
    EndPhase();
  }

  // 7. Repeated replay loop prevention: a replayed load switches to conservative
  //    disambiguation and waits for all remaining older unknown-address stores
  //    rather than speculatively re-issuing and replaying in a loop.
  void PhaseLoopPrevention() {
    Phase("loop-prevention");
    Fresh();
    const uint64_t kAddr = Memory::kBase + 0x600;
    const uint64_t d1 = 0xaaaa000000000001ull;
    const uint64_t d2 = 0xbbbb000000000002ull;
    const uint64_t d3 = 0xcccc000000000003ull;

    SqEnt s1 = NewStore(0, d1, 3, /*addr_valid=*/false, /*data_valid=*/true);
    SqEnt s2 = NewStore(0, d2, 3, /*addr_valid=*/false, /*data_valid=*/true);
    SqEnt s3 = NewStore(0, d3, 3, /*addr_valid=*/false, /*data_valid=*/true);
    AllocStore(s1);
    AllocStore(s2);
    AllocStore(s3);

    LqEnt l = NewLoad(kAddr, 3, false);
    OfferLoad(l);
    RunIdle(3);
    // Initial speculative issue has occurred and completed into LQ.
    Require(last_.lq_issue_ctr == 1, "loop-prev-initial-issue",
            "load did not issue speculatively once");

    // Resolve s1 to kAddr while s2 and s3 remain unresolved.
    FillStore(s1.packed, /*addr_valid=*/true, kAddr, 0, /*data_valid=*/false, 0);
    RunIdle(8);
    Require(last_.lq_replay_ctr == 1, "loop-prev-first-replay",
            "s1 resolution did not trigger first replay");
    // Because l has now replayed once, it must NOT re-issue speculatively while s2/s3 are unknown.
    Require(last_.lq_issue_ctr == 1, "loop-prev-throttled-on-s2",
            "replayed load re-issued speculatively while s2/s3 were still unresolved (issue_ctr=" +
                Dec(last_.lq_issue_ctr) + ")");
    Require(last_.lq_blocked_ctr > 0, "loop-prev-blocked-ctr",
            "throttled load did not count blocked cycles");

    // Resolve s2 to kAddr while s3 remains unresolved.
    FillStore(s2.packed, /*addr_valid=*/true, kAddr, 0, /*data_valid=*/false, 0);
    RunIdle(8);
    Require(last_.lq_replay_ctr == 1 && last_.lq_issue_ctr == 1, "loop-prev-throttled-on-s3",
            "replayed load did not wait for s3 (replays=" + Dec(last_.lq_replay_ctr) +
                ", issues=" + Dec(last_.lq_issue_ctr) + ")");

    // Finally resolve s3 to kAddr: now all older stores have resolved, so l issues a 2nd time
    // and completes with d3.
    FillStore(s3.packed, /*addr_valid=*/true, kAddr, 0, /*data_valid=*/false, 0);
    Settle(1024);

    Require(last_.lq_replay_ctr == 1 && last_.lq_issue_ctr == 2, "loop-prev-bounded",
            "expected exactly 1 replay and 2 issues, got replays=" + Dec(last_.lq_replay_ctr) +
                " issues=" + Dec(last_.lq_issue_ctr));
    Require(last_.lq_result_data == d3 && last_.lq_result_fwd_mask == 0xff, "loop-prev-data",
            "expected d3 0x" + U64(d3) + ", got 0x" + U64(last_.lq_result_data));
    SquashAll(0);
    EndPhase();
  }

  // 8. Tainted younger work revocation: when an older store resolves late to
  //    alias L1, the violation boundary at L1 revokes tainted younger dependent
  //    stores and invalidates already-issued younger loads (L2), while sparing
  //    committed/authorised stores and older stores.
  void PhaseTaintedYoungerWork() {
    Phase("tainted-younger-work");
    Fresh();
    const uint64_t kAddrCommitted = Memory::kBase + 0x700;
    const uint64_t kAddrAlias = Memory::kBase + 0x708;
    const uint64_t kAddrDep = Memory::kBase + 0x710;
    const uint64_t kCommittedData = 0x1111222233334444ull;
    const uint64_t kLateStoreData = 0x5555666677778888ull;
    const uint64_t kTaintedStoreData = 0xbad0bad0bad0bad0ull;

    // Allocate and authorise s_committed (with data_valid=false until recovery
    // completes so it stays resident in SQ without blocking o_sq_inflight).
    SqEnt s_committed = NewStore(kAddrCommitted, kCommittedData, 3, /*addr_valid=*/true,
                                 /*data_valid=*/false);
    AllocStore(s_committed);
    CommitStore(s_committed.packed);
    RunIdle(1);
    Require(last_.sq_auth_cnt == 1, "tainted-committed-auth", "committed store was not authorised");

    // Older store s_late with unknown address.
    SqEnt s_late = NewStore(0, kLateStoreData, 3, /*addr_valid=*/false, /*data_valid=*/true);
    AllocStore(s_late);

    // Younger load l1 at kAddrAlias speculatively bypasses s_late and completes
    // into LQ (held before handoff because s_late is still unresolved).
    LqEnt l1 = NewLoad(kAddrAlias, 3, false);
    OfferLoad(l1);
    RunIdle(6);
    Require(last_.lq_issue_ctr == 1 && last_.lq_rsp_ctr == 1, "tainted-l1-spec-done",
            "l1 did not complete speculative memory read into LQ");

    // Dependent younger store s_tainted (unauthorised) and younger load l2 at kAddrDep
    // which forwards the tainted data from s_tainted.
    SqEnt s_tainted = NewStore(kAddrDep, kTaintedStoreData, 3, true, true);
    AllocStore(s_tainted);
    LqEnt l2 = NewLoad(kAddrDep, 3, false);
    OfferLoad(l2);
    RunIdle(6);
    Require(last_.lq_issue_ctr == 2 && last_.lq_rsp_ctr == 2, "tainted-l2-spec-done",
            "younger load l2 did not issue and buffer tainted forward");

    // Now s_late resolves its address to kAddrAlias, triggering a late-alias
    // violation at l1 on the next cycle.
    FillStore(s_late.packed, /*addr_valid=*/true, kAddrAlias, 0, /*data_valid=*/false, 0);

    // On the cycle after s_late's fill, u_lq asserts violation_valid_o naming l1,
    // and the replay redirect revokes the dependent younger store s_tainted while
    // sparing s_committed (authorised) and s_late (older than l1).
    SquashFrom(s_tainted.id.rob_index, (s_tainted.id.rob_index + 1u) % g_.rob_slots,
               s_tainted.id.rob_gen);
    Require(last_.lq_violation_valid && last_.lq_violation_id == l1.packed,
            "tainted-violation-boundary",
            "expected violation_valid_o naming oldest affected load l1");

    // Supply s_committed's data so the preserved committed store drains to memory.
    FillStore(s_committed.packed, /*addr_valid=*/false, 0, 0, /*data_valid=*/true, kCommittedData);
    Settle(1024);
    for (int i = 0; i < 16; i++) Cycle(DefaultStim(), false);

    // Both l1 and l2 must have replayed (2 total replays, 4 total issues).
    Require(last_.lq_replay_ctr == 2 && last_.lq_issue_ctr == 4, "tainted-both-replayed",
            "expected both l1 and younger l2 to replay (replays=" + Dec(last_.lq_replay_ctr) +
                ", issues=" + Dec(last_.lq_issue_ctr) + ")");
    Require(retired_results_.size() == 2, "tainted-retired-count", "expected 2 retired loads");
    Require(retired_results_[0].data == kLateStoreData && retired_results_[0].mask == 0xff,
            "tainted-l1-result", "l1 did not retire s_late data");
    const uint64_t clean_dep_mem = mem_.LaneRead(kAddrDep);
    Require(retired_results_[1].data == clean_dep_mem && retired_results_[1].mask == 0x00,
            "tainted-l2-result",
            "younger load l2 retired tainted store data 0x" + U64(retired_results_[1].data));
    // Committed store must have survived the squash and written kCommittedData to memory.
    Require(mem_.LaneRead(kAddrCommitted) == kCommittedData, "tainted-committed-preserved",
            "committed store was lost across late-alias recovery");
    SquashAll(0);
    EndPhase();
  }

  // 9. Speculation on/off equivalence: running the same store/load/late-fill
  //    sequence with spec_en = true and spec_en = false produces identical
  //    architectural load results and forward masks.
  void PhaseSpecOnOffEquivalence() {
    Phase("spec-on-off-equiv");
    auto run_trace = [&](bool spec_mode, uint32_t* out_replays) -> std::vector<Expected> {
      Fresh();
      spec_en_ = spec_mode;
      const uint64_t base = Memory::kBase + 0x900;
      SqEnt s0 = NewStore(base + 0, 0x0102030405060708ull, 3, true, true);
      SqEnt s1 = NewStore(0, 0xa1a2a3a4a5a6a7a8ull, 3, false, true);
      SqEnt s2 = NewStore(0, 0xb1b2b3b4ull, 2, false, true);
      AllocStore(s0);
      AllocStore(s1);
      AllocStore(s2);

      lq_lat_ = 3;
      OfferLoad(NewLoad(base + 0, 3, false));   // aliases s1 once resolved
      OfferLoad(NewLoad(base + 8, 3, false));   // non-aliasing with s1, partial alias with s2
      OfferLoad(NewLoad(base + 16, 2, true));   // non-aliasing with all stores
      RunIdle(4);

      FillStore(s1.packed, true, base + 0, 0, false, 0);
      RunIdle(3);
      FillStore(s2.packed, true, base + 12, 0, false, 0);
      Settle(1024);
      lq_lat_ = 0;
      *out_replays = last_.lq_replay_ctr;
      std::vector<Expected> res = retired_results_;
      SquashAll(0);
      return res;
    };

    uint32_t replays_on = 0, replays_off = 0;
    const std::vector<Expected> res_on = run_trace(true, &replays_on);
    const std::vector<Expected> res_off = run_trace(false, &replays_off);

    Require(replays_on > 0, "equiv-spec-on-replayed", "spec_en=1 did not trigger replay");
    Require(replays_off == 0, "equiv-spec-off-no-replay", "spec_en=0 triggered a replay");
    Require(res_on.size() == res_off.size() && res_on.size() == 3, "equiv-count",
            "retired load count mismatch between spec_en=1 and spec_en=0");
    for (size_t i = 0; i < res_on.size(); i++) {
      Require(res_on[i].data == res_off[i].data && res_on[i].mask == res_off[i].mask &&
                  res_on[i].fault == res_off[i].fault,
              "equiv-result",
              "load " + Dec(i) + " differed between spec_en=1 (0x" + U64(res_on[i].data) +
                  " mask " + U32(res_on[i].mask) + ") and spec_en=0 (0x" + U64(res_off[i].data) +
                  " mask " + U32(res_off[i].mask) + ")");
    }
    EndPhase();
  }

  // 10. Random soak with speculative disambiguation enabled.
  void PhaseSoak(uint64_t seed, int cycles) {
    Phase("soak");
    Fresh();
    mosaic::Rng rng(seed);
    std::vector<uint32_t> need_addr;
    std::vector<uint32_t> need_data;

    for (int i = 0; i < cycles; i++) {
      const bool epoch_end = ((i % 120) == 119);
      if (epoch_end && (!shadow_sq_.empty() || !shadow_lq_.empty())) {
        lq_lat_ = 0;
        lq_result_ready_ = true;
        lq_mem_ready_ = true;
        for (size_t j = 0; j < shadow_sq_.size(); j++) {
          const SqEnt& e = shadow_sq_[j];
          if (!e.addr_valid || !e.data_valid) {
            FillStore(e.packed, true, Memory::kBase + 0x1000 + 8 * uint64_t(j % 4), 0, true,
                      (uint64_t(j) + 1) * 0x0101010101010101ull);
          }
        }
        need_addr.clear();
        need_data.clear();
        Settle(1024);
        SquashAll(0);
        RunIdle(2);
        next_seq_ = 0;
        continue;
      }

      Stim s = DefaultStim();
      if (rng.Chance(20)) s.lq_result_ready = false;
      if (rng.Chance(20)) s.lq_latency = rng.Below(4);
      if (rng.Chance(15)) s.sq_latency = rng.Below(3);
      if (rng.Chance(10)) s.lq_mem_req_ready = false;

      if (rng.Chance(55) && shadow_sq_.size() < g_.sq_entries) {
        const uint32_t size = rng.Below(4);
        const uint32_t align = SizeBytes(size);
        const uint64_t addr =
            Memory::kBase + 0x1000 + 8 * rng.Below(4) + align * rng.Below(8 / align);
        const uint64_t data = (uint64_t(rng.Next()) << 17) ^ rng.Next();
        const bool av = !rng.Chance(35);
        const bool dv = !rng.Chance(15);
        SqEnt e = NewStore(addr, data, size, av, dv);
        s.sq_alloc_valid = true;
        s.sq_alloc_id = e.packed;
        s.sq_alloc_seq = e.seq;
        s.sq_alloc_base = e.base;
        s.sq_alloc_imm = e.imm;
        s.sq_alloc_size = e.size;
        s.sq_alloc_addr_valid = e.addr_valid;
        s.sq_alloc_data = e.data;
        s.sq_alloc_data_valid = e.data_valid;
        if (!av) need_addr.push_back(e.packed);
        if (!dv) need_data.push_back(e.packed);
      }

      if (!need_addr.empty() && rng.Chance(50)) {
        const size_t pick = rng.Below(uint32_t(need_addr.size()));
        const uint32_t packed = need_addr[pick];
        const uint64_t addr = Memory::kBase + 0x1000 + 8 * rng.Below(4);
        s.sq_fill_valid = true;
        s.sq_fill_id = packed;
        s.sq_fill_base = addr;
        s.sq_fill_addr_valid = true;
        need_addr.erase(need_addr.begin() + long(pick));
      } else if (!need_data.empty() && rng.Chance(50)) {
        const size_t pick = rng.Below(uint32_t(need_data.size()));
        const uint32_t packed = need_data[pick];
        s.sq_fill_valid = true;
        s.sq_fill_id = packed;
        s.sq_fill_data = (uint64_t(rng.Next()) << 21) ^ rng.Next();
        s.sq_fill_data_valid = true;
        need_data.erase(need_data.begin() + long(pick));
      }

      if (rng.Chance(30) && shadow_lq_.size() < 4 && !s.lq_alloc_valid) {
        const uint32_t size = rng.Below(4);
        const uint32_t align = SizeBytes(size);
        const uint64_t addr =
            Memory::kBase + 0x1000 + 8 * rng.Below(4) + align * rng.Below(8 / align);
        const bool sign = rng.Chance(50);
        LqEnt e = NewLoad(addr, size, sign);
        s.lq_alloc_valid = true;
        s.lq_alloc_id = e.packed;
        s.lq_alloc_seq = e.seq;
        s.lq_alloc_base = e.base;
        s.lq_alloc_imm = e.imm;
        s.lq_alloc_size = e.size;
        s.lq_alloc_signed = e.sign;
      }

      Cycle(s, false);
      if (shadow_lq_.empty() && shadow_sq_.empty()) next_seq_ = 0;
    }

    lq_lat_ = 0;
    lq_result_ready_ = true;
    lq_mem_ready_ = true;
    for (size_t i = 0; i < shadow_sq_.size(); i++) {
      const SqEnt& e = shadow_sq_[i];
      if (!e.addr_valid || !e.data_valid) {
        FillStore(e.packed, true, Memory::kBase + 0x1000 + 8 * uint64_t(i % 4), 0, true,
                  (uint64_t(i) + 1) * 0x0101010101010101ull);
      }
    }
    Settle(4096);
    Require(shadow_lq_.empty(), "soak", "the load queue did not empty");
    SquashAll(0);
    RunIdle(2);
    Require(shadow_sq_.empty(), "soak", "the store queue did not empty");
    Require(last_.lq_replay_ctr > 0, "soak-replays", "the soak never triggered a late-alias replay");
    Require(last_.lq_fwd_byte_ctr > 0, "soak-fwd", "the soak never forwarded a byte");
    Require(last_.lq_mem_byte_ctr > 0, "soak-mem", "the soak never read a byte from memory");
    EndPhase();
  }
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

  mosaic::Reporter reporter(options, std::string("Verilator ") + Verilated::productVersion());
  mosaic::ClockDriver clk;
  Vmosaic_load_queue_tb dut;

  std::string detail;
  bool passed = true;
  Bench bench(&dut, &clk, options.max_cycles);

  try {
    dut.clk = 0;
    dut.rst = 0;
    dut.eval();
    bench.ReadGeometry();

    bench.PhaseResetState();
    bench.PhaseNonAliasingLateStore();
    bench.PhaseAliasingInflightReplay();
    bench.PhaseAliasingPostResponseReplay();
    bench.PhasePartialByteLateAlias();
    bench.PhaseSupersedeSnapshot();
    bench.PhaseLoopPrevention();
    bench.PhaseTaintedYoungerWork();
    bench.PhaseSpecOnOffEquivalence();
    bench.PhaseSoak(options.seed, 2500);

    Require(bench.run_loads() > 0, "coverage", "no load was ever allocated");
    Require(bench.run_stores() > 0, "coverage", "no store was ever allocated");
    Require(bench.run_replays() > 0, "coverage", "no replay was ever triggered");

    detail = "speculative memory disambiguation and late-alias replay contract holds: " +
             std::to_string(bench.checks()) + " checks over " +
             std::to_string(clk.cycle()) + " cycles; " + std::to_string(bench.run_loads()) +
             " loads, " + std::to_string(bench.run_stores()) + " stores, " +
             std::to_string(bench.run_replays()) + " replays, " +
             std::to_string(bench.run_fwd_bytes()) + " forwarded bytes, " +
             std::to_string(bench.run_mem_bytes()) + " memory bytes, seed " +
             std::to_string(options.seed);
  } catch (const Failure& f) {
    reporter.Mismatch(f.what, "contract holds", "contract violated");
    passed = false;
    detail = "contract violated after " + std::to_string(bench.checks()) + " checks: " + f.what;
    std::printf("FAILED AFTER %llu CHECKS\n", static_cast<unsigned long long>(bench.checks()));
  }

  dut.final();
  reporter.Check(passed, "no contract violation in any phase");
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
