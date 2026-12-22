// ============================================================================
// tb_icache.cpp -- Unit verification for `rtl/core/frontend/mosaic_icache.sv`
//
// Exercises:
//   1. Cold reset state & zeroed counters
//   2. Cacheable cold miss -> 8-beat 64B line fill (`mem_req_size_o == 3`)
//      with `mem_req_ready_i` and `rsp_ready_i` backpressure stability
//   3. Single-cycle-BRAM-read cache hits across words in the filled 64B line
//   4. 2-way set associativity + LRU victim selection & retention
//   5. Non-cacheable/MMIO/boot-ROM bypass preserving exact address & size
//   6. Bus fault during refill (aborts fill, delivers `rsp_fault_o`, no install)
//      and bypass fault
//   7. Request cancellation (`req_cancel_i`) during lookup and mid-fill
//   8. Single-cycle `fence_i_i` invalidation (both warmed-line flush AND
//      poisoning an in-flight miss fill started before `fence_i_i`) -- fails
//      non-zero under `-DMOSAIC_ICACHE_MUTANT_STALE_FENCEI`.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <map>
#include <string>

#include "sim_common.h"
#include "Vmosaic_icache.h"

namespace {

void Eval(Vmosaic_icache* dut) {
  dut->clk = 0;
  dut->eval();
}

void Step(Vmosaic_icache* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void Reset(Vmosaic_icache* dut, mosaic::ClockDriver* clk) {
  dut->rst_n = 0;
  dut->fence_i_i = 0;
  dut->req_valid_i = 0;
  dut->req_addr_i = 0;
  dut->req_size_i = 2;
  dut->req_cacheable_i = 1;
  dut->req_cancel_i = 0;
  dut->rsp_ready_i = 1;
  dut->mem_req_ready_i = 1;
  dut->mem_rsp_valid_i = 0;
  dut->mem_rsp_rdata_i = 0;
  dut->mem_rsp_fault_i = 0;
  for (int i = 0; i < 4; ++i) {
    Step(dut, clk);
  }
  dut->rst_n = 1;
  Step(dut, clk);
}

struct MemModel {
  std::map<uint64_t, uint64_t> mem;
  std::map<uint64_t, bool> fault_addr;
  uint32_t req_count = 0;
  bool stall_req = false;
  int req_stall_cycles = 0;
  int rsp_delay = 0;

  bool pending = false;
  uint64_t pend_addr = 0;
  uint8_t pend_size = 0;
  int wait_cycles = 0;
  uint64_t last_req_addr = 0;
  uint8_t last_req_size = 0;

  void WriteWord(uint64_t addr, uint64_t val) { mem[addr & ~7ULL] = val; }

  uint64_t ReadWord(uint64_t addr) const {
    auto it = mem.find(addr & ~7ULL);
    return (it == mem.end()) ? 0ULL : it->second;
  }

  void DriveBeforeEdge(Vmosaic_icache* dut) {
    if (req_stall_cycles > 0) {
      dut->mem_req_ready_i = 0;
    } else {
      dut->mem_req_ready_i = stall_req ? 0 : 1;
    }

    if (pending && wait_cycles == 0) {
      dut->mem_rsp_valid_i = 1;
      auto fit = fault_addr.find(pend_addr & ~7ULL);
      bool f = (fit != fault_addr.end() && fit->second);
      dut->mem_rsp_fault_i = f ? 1 : 0;
      dut->mem_rsp_rdata_i = f ? 0ULL : ReadWord(pend_addr);
    } else {
      dut->mem_rsp_valid_i = 0;
      dut->mem_rsp_fault_i = 0;
      dut->mem_rsp_rdata_i = 0;
    }
    Eval(dut);
  }

  void SampleAtEdge(Vmosaic_icache* dut, mosaic::Reporter* rep) {
    // Check response consumption first
    if (dut->mem_rsp_valid_i && dut->mem_rsp_ready_o) {
      pending = false;
    } else if (pending && wait_cycles > 0) {
      --wait_cycles;
    }

    if (req_stall_cycles > 0) {
      --req_stall_cycles;
    }

    if (dut->mem_req_valid_o && dut->mem_req_ready_i) {
      if (pending) {
        rep->Check(false, "memory model saw overlapping mem_req while response pending");
      }
      pending = true;
      pend_addr = dut->mem_req_addr_o;
      pend_size = dut->mem_req_size_o;
      last_req_addr = pend_addr;
      last_req_size = pend_size;
      wait_cycles = rsp_delay;
      ++req_count;
    }
  }
};

struct FetchResult {
  bool ok = false;
  uint64_t rdata = 0;
  bool fault = false;
  uint32_t mem_reqs = 0;
};

FetchResult DoFetch(Vmosaic_icache* dut,
                    mosaic::ClockDriver* clk,
                    MemModel* mem,
                    mosaic::Reporter* rep,
                    uint64_t addr,
                    uint8_t size,
                    bool cacheable,
                    int rsp_stall_cycles = 0,
                    int max_cycles = 100) {
  FetchResult res;
  const uint32_t start_reqs = mem->req_count;

  // Present request until accepted
  bool accepted = false;
  for (int cyc = 0; cyc < max_cycles; ++cyc) {
    dut->req_valid_i = accepted ? 0 : 1;
    dut->req_addr_i = addr;
    dut->req_size_i = size;
    dut->req_cacheable_i = cacheable ? 1 : 0;
    dut->rsp_ready_i = (rsp_stall_cycles > 0) ? 0 : 1;

    mem->DriveBeforeEdge(dut);

    // Check valid/ready stability on mem_req_valid_o if stalled
    const bool mem_valid_pre = dut->mem_req_valid_o;
    const uint64_t mem_addr_pre = dut->mem_req_addr_o;
    const uint8_t mem_size_pre = dut->mem_req_size_o;
    const bool mem_ready_pre = dut->mem_req_ready_i;

    const bool req_accepted_now = (!accepted) && dut->req_valid_i && dut->req_ready_o;
    const bool rsp_seen_now = dut->rsp_valid_o;
    const uint64_t rsp_data_now = dut->rsp_rdata_o;
    const bool rsp_fault_now = dut->rsp_fault_o != 0;
    const bool rsp_consumed_now = rsp_seen_now && dut->rsp_ready_i;

    if (rsp_seen_now && !dut->rsp_ready_i && rsp_stall_cycles > 0) {
      --rsp_stall_cycles;
    }

    mem->SampleAtEdge(dut, rep);
    dut->clk = 1;
    dut->eval();
    clk->Tick();

    if (mem_valid_pre && !mem_ready_pre) {
      Eval(dut);
      rep->Check(dut->mem_req_valid_o == 1 &&
                     dut->mem_req_addr_o == mem_addr_pre &&
                     dut->mem_req_size_o == mem_size_pre,
                 "mem_req_valid_o and payload stay stable under !mem_req_ready_i");
    }

    if (req_accepted_now) {
      accepted = true;
      dut->req_valid_i = 0;
    }

    if (rsp_consumed_now) {
      res.ok = true;
      res.rdata = rsp_data_now;
      res.fault = rsp_fault_now;
      res.mem_reqs = mem->req_count - start_reqs;
      return res;
    }
  }
  return res;
}

void RunICacheSuite(Vmosaic_icache* dut,
                    mosaic::ClockDriver* clk,
                    mosaic::Reporter* rep) {
  MemModel mem;
  Reset(dut, clk);

  // 1. Cold reset counters
  rep->Check(dut->hit_ctr_o == 0 && dut->miss_ctr_o == 0 &&
                 dut->bypass_ctr_o == 0 && dut->fencei_ctr_o == 0,
             "reset initializes all counters to 0");
  rep->Check(dut->rsp_valid_o == 0, "reset clears rsp_valid_o");

  // Populate backing RAM lines (64B line at 0x8000_0040 -> set 1, tag 0x80000)
  for (uint64_t w = 0; w < 8; ++w) {
    mem.WriteWord(0x80000040ULL + w * 8ULL, 0xA000000000000000ULL | w);
    mem.WriteWord(0x80001040ULL + w * 8ULL, 0xB000000000000000ULL | w);  // same set 1, way 1
    mem.WriteWord(0x80002040ULL + w * 8ULL, 0xC000000000000000ULL | w);  // same set 1, evicts LRU
  }

  // 2. Cold miss with mem_req_ready_i stall & rsp_ready_i backpressure
  mem.req_stall_cycles = 2;
  FetchResult r1 = DoFetch(dut, clk, &mem, rep, 0x80000048ULL, 2, true, 2);
  rep->Check(r1.ok && !r1.fault && r1.rdata == 0xA000000000000001ULL,
             "cold miss returns exact doubleword for beat 1");
  rep->Check(r1.mem_reqs == 8, "cold miss fills full 64B line in 8 beats");
  rep->Check(mem.last_req_size == 3 && mem.last_req_addr == 0x80000078ULL,
             "line fill issues 8B (size=3) beats ending at beat 7");
  rep->Check(dut->miss_ctr_o == 1 && dut->hit_ctr_o == 0, "miss counter == 1");

  // 3. Cache hits on beat 0, beat 1 (+4 offset), beat 7 with 0 memory traffic
  FetchResult h0 = DoFetch(dut, clk, &mem, rep, 0x80000040ULL, 2, true);
  FetchResult h1 = DoFetch(dut, clk, &mem, rep, 0x8000004CULL, 2, true);
  FetchResult h7 = DoFetch(dut, clk, &mem, rep, 0x80000078ULL, 3, true);
  rep->Check(h0.ok && h0.rdata == 0xA000000000000000ULL && h0.mem_reqs == 0,
             "beat 0 hits in cache with zero memory traffic");
  rep->Check(h1.ok && h1.rdata == 0xA000000000000001ULL && h1.mem_reqs == 0,
             "beat 1 (+4 word) hits in cache with zero memory traffic");
  rep->Check(h7.ok && h7.rdata == 0xA000000000000007ULL && h7.mem_reqs == 0,
             "beat 7 hits in cache with zero memory traffic");
  rep->Check(dut->hit_ctr_o == 3 && dut->miss_ctr_o == 1, "hit counter == 3");

  // 4. 2-way associativity & LRU replacement in set 1
  FetchResult b_miss = DoFetch(dut, clk, &mem, rep, 0x80001050ULL, 2, true);
  rep->Check(b_miss.ok && b_miss.rdata == 0xB000000000000002ULL && b_miss.mem_reqs == 8,
             "second tag in set 1 installs into way 1");
  // Touch Tag A (way 0) -> way 1 (Tag B) becomes LRU victim
  FetchResult a_touch = DoFetch(dut, clk, &mem, rep, 0x80000058ULL, 2, true);
  rep->Check(a_touch.ok && a_touch.rdata == 0xA000000000000003ULL && a_touch.mem_reqs == 0,
             "touching Tag A hits and updates LRU to evict Tag B");
  // Fetch Tag C -> must evict Tag B (way 1), keeping Tag A (way 0)
  FetchResult c_miss = DoFetch(dut, clk, &mem, rep, 0x80002060ULL, 2, true);
  rep->Check(c_miss.ok && c_miss.rdata == 0xC000000000000004ULL && c_miss.mem_reqs == 8,
             "Tag C installs into LRU way 1");
  FetchResult a_still = DoFetch(dut, clk, &mem, rep, 0x80000040ULL, 2, true);
  rep->Check(a_still.ok && a_still.rdata == 0xA000000000000000ULL && a_still.mem_reqs == 0,
             "Tag A retained in way 0 (LRU verified)");
  FetchResult c_hit = DoFetch(dut, clk, &mem, rep, 0x80002048ULL, 2, true);
  rep->Check(c_hit.ok && c_hit.rdata == 0xC000000000000001ULL && c_hit.mem_reqs == 0,
             "Tag C hits in way 1");
  // Now Tag B was evicted -> must miss
  const uint32_t misses_before_b = dut->miss_ctr_o;
  FetchResult b_re = DoFetch(dut, clk, &mem, rep, 0x80001040ULL, 2, true);
  rep->Check(b_re.ok && b_re.mem_reqs == 8 && dut->miss_ctr_o == misses_before_b + 1,
             "evicted Tag B misses on re-fetch");

  // 5. Non-cacheable/MMIO/boot-ROM bypass preserving addr & size
  mem.WriteWord(0x00000000ULL, 0x1122334455667788ULL);
  mem.WriteWord(0x00100008ULL, 0xCAFE00000000BEEFULL);
  FetchResult bp1 = DoFetch(dut, clk, &mem, rep, 0x00000004ULL, 2, false);
  rep->Check(bp1.ok && !bp1.fault && bp1.mem_reqs == 1 &&
                 mem.last_req_addr == 0x00000004ULL && mem.last_req_size == 2 &&
                 bp1.rdata == 0x1122334455667788ULL,
             "boot-ROM bypass preserves exact addr & size=2 in single beat");
  FetchResult bp2 = DoFetch(dut, clk, &mem, rep, 0x0010000AULL, 1, false);
  rep->Check(bp2.ok && !bp2.fault && bp2.mem_reqs == 1 &&
                 mem.last_req_addr == 0x0010000AULL && mem.last_req_size == 1 &&
                 bp2.rdata == 0xCAFE00000000BEEFULL,
             "MMIO bypass preserves exact addr & size=1");
  FetchResult bp3 = DoFetch(dut, clk, &mem, rep, 0x00000004ULL, 2, false);
  rep->Check(bp3.ok && bp3.mem_reqs == 1 && dut->bypass_ctr_o == 3,
             "second non-cacheable fetch also bypasses (never cached)");

  // 6. Bus fault during refill & bypass fault
  for (uint64_t w = 0; w < 8; ++w) {
    mem.WriteWord(0x80003040ULL + w * 8ULL, 0xF000000000000000ULL | w);
  }
  mem.fault_addr[0x80003050ULL] = true;  // fault on beat 2
  FetchResult f_fill = DoFetch(dut, clk, &mem, rep, 0x80003040ULL, 2, true);
  rep->Check(f_fill.ok && f_fill.fault && f_fill.mem_reqs == 3,
             "fault on beat 2 aborts remaining beats and delivers rsp_fault_o");
  // Clear fault and re-fetch: must miss (never installed!)
  mem.fault_addr[0x80003050ULL] = false;
  FetchResult f_retry = DoFetch(dut, clk, &mem, rep, 0x80003040ULL, 2, true);
  rep->Check(f_retry.ok && !f_retry.fault && f_retry.mem_reqs == 8 &&
                 f_retry.rdata == 0xF000000000000000ULL,
             "faulted refill was not installed; clean retry fills and succeeds");
  mem.fault_addr[0x00100020ULL] = true;
  FetchResult f_bp = DoFetch(dut, clk, &mem, rep, 0x00100020ULL, 2, false);
  rep->Check(f_bp.ok && f_bp.fault && f_bp.mem_reqs == 1, "bypass fault forwarded");

  // 7. Request cancellation (`req_cancel_i`) mid-fill
  for (uint64_t w = 0; w < 8; ++w) {
    mem.WriteWord(0x80004040ULL + w * 8ULL, 0xE000000000000000ULL | w);
  }
  const uint32_t reqs_before_cancel = mem.req_count;
  // Issue fetch to 0x80004040
  dut->req_valid_i = 1;
  dut->req_addr_i = 0x80004040ULL;
  dut->req_size_i = 2;
  dut->req_cacheable_i = 1;
  dut->req_cancel_i = 0;
  dut->rsp_ready_i = 1;
  mem.DriveBeforeEdge(dut);
  while (!(dut->req_valid_i && dut->req_ready_o)) {
    mem.SampleAtEdge(dut, rep);
    Step(dut, clk);
    mem.DriveBeforeEdge(dut);
  }
  mem.SampleAtEdge(dut, rep);
  Step(dut, clk);
  dut->req_valid_i = 0;
  // Wait until 2 beats issued
  while ((mem.req_count - reqs_before_cancel) < 2) {
    mem.DriveBeforeEdge(dut);
    mem.SampleAtEdge(dut, rep);
    Step(dut, clk);
  }
  // Pulse req_cancel_i
  dut->req_cancel_i = 1;
  bool saw_spurious_rsp = false;
  for (int i = 0; i < 6; ++i) {
    mem.DriveBeforeEdge(dut);
    if (dut->rsp_valid_o) saw_spurious_rsp = true;
    mem.SampleAtEdge(dut, rep);
    Step(dut, clk);
    dut->req_cancel_i = 0;
  }
  rep->Check(!saw_spurious_rsp, "cancelled miss suppresses rsp_valid_o");
  rep->Check((mem.req_count - reqs_before_cancel) < 8,
             "cancelled miss aborts remaining refill beats");
  FetchResult after_cancel = DoFetch(dut, clk, &mem, rep, 0x80004040ULL, 2, true);
  rep->Check(after_cancel.ok && after_cancel.mem_reqs == 8,
             "cancelled miss never installed partial line");

  // 8a. FENCE.I invalidation of warmed line (catches MOSAIC_ICACHE_MUTANT_STALE_FENCEI)
  for (uint64_t w = 0; w < 8; ++w) {
    mem.WriteWord(0x80005080ULL + w * 8ULL, 0x11111111AAAA0000ULL | w);
  }
  FetchResult f8a_1 = DoFetch(dut, clk, &mem, rep, 0x80005080ULL, 2, true);
  rep->Check(f8a_1.ok && f8a_1.rdata == 0x11111111AAAA0000ULL, "warmed line 8a loaded");
  // Modify code in backing memory before FENCE.I
  for (uint64_t w = 0; w < 8; ++w) {
    mem.WriteWord(0x80005080ULL + w * 8ULL, 0x22222222BBBB0000ULL | w);
  }
  const uint32_t fi_before = dut->fencei_ctr_o;
  dut->fence_i_i = 1;
  mem.DriveBeforeEdge(dut);
  mem.SampleAtEdge(dut, rep);
  Step(dut, clk);
  dut->fence_i_i = 0;
  Eval(dut);
  rep->Check(dut->fencei_ctr_o == fi_before + 1, "fence_i_i increments fencei_ctr_o");
  FetchResult f8a_2 = DoFetch(dut, clk, &mem, rep, 0x80005080ULL, 2, true);
  rep->Check(f8a_2.ok && f8a_2.mem_reqs == 8 && f8a_2.rdata == 0x22222222BBBB0000ULL,
             "post-FENCE.I fetch misses and observes updated instruction (not stale)");

  // 8b. FENCE.I while miss fill is in flight (must poison fill so stale line NEVER installs!)
  for (uint64_t w = 0; w < 8; ++w) {
    mem.WriteWord(0x800060C0ULL + w * 8ULL, 0xDEADBEEF00000000ULL | w);
  }
  dut->req_valid_i = 1;
  dut->req_addr_i = 0x800060C0ULL;
  dut->req_size_i = 2;
  dut->req_cacheable_i = 1;
  dut->req_cancel_i = 0;
  dut->rsp_ready_i = 1;
  mem.DriveBeforeEdge(dut);
  while (!(dut->req_valid_i && dut->req_ready_o)) {
    mem.SampleAtEdge(dut, rep);
    Step(dut, clk);
    mem.DriveBeforeEdge(dut);
  }
  mem.SampleAtEdge(dut, rep);
  Step(dut, clk);
  dut->req_valid_i = 0;

  const uint32_t reqs_8b = mem.req_count;
  while ((mem.req_count - reqs_8b) < 3) {
    mem.DriveBeforeEdge(dut);
    mem.SampleAtEdge(dut, rep);
    Step(dut, clk);
  }
  // Pulse fence_i_i mid-fill!
  dut->fence_i_i = 1;
  mem.DriveBeforeEdge(dut);
  mem.SampleAtEdge(dut, rep);
  Step(dut, clk);
  dut->fence_i_i = 0;

  // Let the in-flight fill finish draining to rsp_valid_o
  bool got_inflight_rsp = false;
  for (int i = 0; i < 40; ++i) {
    mem.DriveBeforeEdge(dut);
    if (dut->rsp_valid_o && dut->rsp_ready_i) {
      got_inflight_rsp = true;
      mem.SampleAtEdge(dut, rep);
      Step(dut, clk);
      break;
    }
    mem.SampleAtEdge(dut, rep);
    Step(dut, clk);
  }
  rep->Check(got_inflight_rsp, "in-flight fill completed drain after FENCE.I");

  // Update backing memory with fresh instructions; next fetch MUST miss and return fresh!
  for (uint64_t w = 0; w < 8; ++w) {
    mem.WriteWord(0x800060C0ULL + w * 8ULL, 0xCAFEF00D00000000ULL | w);
  }
  FetchResult f8b_post = DoFetch(dut, clk, &mem, rep, 0x800060C0ULL, 2, true);
  rep->Check(f8b_post.ok && f8b_post.mem_reqs == 8 &&
                 f8b_post.rdata == 0xCAFEF00D00000000ULL,
             "pre-FENCE.I in-flight fill did NOT install stale line; post-FENCE.I misses & reads fresh");
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "usage: %s --case <id> ...\n%s\n", argv[0], error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  mosaic::ClockDriver clk;
  Vmosaic_icache dut;

  RunICacheSuite(&dut, &clk, &reporter);

  const int cycles = static_cast<int>(clk.cycle());
  if (reporter.failures() != 0) {
    return reporter.Finish("FAIL",
                           "checks=" + std::to_string(reporter.checks()) +
                               " cycles=" + std::to_string(cycles));
  }
  return reporter.Finish("PASS",
                         "checks=" + std::to_string(reporter.checks()) +
                             " cycles=" + std::to_string(cycles));
}
