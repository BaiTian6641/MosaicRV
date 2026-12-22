// ============================================================================
// tb_w4_amo_unit_pipe240.cpp -- Verilator bit-exact equivalence verification
// for `w4_amo_unit_pipe240` vs canonical `rtl/core/lsu_cache/mosaic_amo_unit.sv`.
// Exercises 4,000 randomized Zacas/Zabha/RV64A CAS operations across all sizes
// (B/H/W/D/Q), byte lanes, hit/miss, misalignment, PMP deny, and bus faults,
// verifying 100% bit-exact memory state, responses, write-beat suppression,
// staging outputs, and unbroken `cas_lock_o` atomicity.
// ============================================================================

#include "Vtb_w4_amo_unit_pipe240_top.h"
#include "verilated.h"
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <array>

static uint64_t rng_state = 0x9E3779B97F4A7C15ULL;
static inline uint64_t xorshift64() {
  uint64_t x = rng_state;
  x ^= x << 13;
  x ^= x >> 7;
  x ^= x << 17;
  rng_state = x;
  return x;
}

struct MemPort {
  std::array<uint64_t, 16> mem{};
  bool pending = false;
  bool is_we = false;
  uint64_t rdata = 0;
  bool fault = false;
  int writes = 0;
  int reads = 0;
  bool lock_seen_high = false;
  bool lock_dropped_mid_txn = false;
};

static inline void tick(Vtb_w4_amo_unit_pipe240_top *top) {
  top->clk_i = 0;
  top->eval();
  top->clk_i = 1;
  top->eval();
}

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  auto *top = new Vtb_w4_amo_unit_pipe240_top;

  top->rst_i = 1;
  top->alloc_valid_i = 0;
  top->taken_i = 0;
  top->flush_i = 0;
  top->ref_cas_req_valid_i = 0;
  top->dut_cas_req_valid_i = 0;
  top->ref_cas_rsp_ready_i = 0;
  top->dut_cas_rsp_ready_i = 0;
  top->ref_cas_mem_req_ready_i = 1;
  top->dut_cas_mem_req_ready_i = 1;
  top->ref_cas_mem_rsp_valid_i = 0;
  top->dut_cas_mem_rsp_valid_i = 0;
  for (int i = 0; i < 4; ++i) tick(top);
  top->rst_i = 0;

  // 1) Staging equivalence stress (200 cycles)
  for (int c = 0; c < 200; ++c) {
    uint64_t r = xorshift64();
    top->alloc_valid_i   = (r & 1);
    top->alloc_id_raw_i  = (r >> 1) & 0xFF;
    top->alloc_op_raw_i  = (r >> 9) & 0x0F;
    top->alloc_aq_i      = (r >> 14) & 1;
    top->alloc_rl_i      = (r >> 15) & 1;
    top->alloc_is_amo_i  = (r >> 16) & 1;
    top->alloc_is_lr_i   = (r >> 17) & 1;
    top->alloc_is_sc_i   = (r >> 18) & 1;
    top->alloc_operand_i = xorshift64();
    top->taken_i         = ((r >> 19) & 3) == 0;
    top->flush_i         = ((r >> 21) & 7) == 0;
    top->probe_id_raw_i  = (r >> 24) & 0xFF;
    tick(top);
    if (top->ref_match_o != top->dut_match_o ||
        top->ref_stage_flags_o != top->dut_stage_flags_o ||
        (top->ref_match_o && top->ref_operand_o != top->dut_operand_o)) {
      std::fprintf(stderr, "FAIL: staging mismatch at cycle %d\n", c);
      delete top;
      return 1;
    }
  }
  top->alloc_valid_i = 0;
  top->taken_i = 0;
  top->flush_i = 1;
  tick(top);
  top->flush_i = 0;

  // 2) 4,000 randomized CAS transactions across B/H/W/D/Q, lanes, hit/miss, faults
  const int N_TXNS = 4000;
  int hits = 0, misses = 0, faults = 0, quad_ops = 0;

  MemPort ref_m, dut_m;
  for (size_t i = 0; i < ref_m.mem.size(); ++i) {
    uint64_t v = xorshift64();
    ref_m.mem[i] = v;
    dut_m.mem[i] = v;
  }

  for (int t = 0; t < N_TXNS; ++t) {
    uint64_t r = xorshift64();
    // Choose size: 0=B, 1=H, 2=W, 3=D, 4=Q
    int sz_sel = t % 5;
    uint8_t size_code = (sz_sel == 4) ? 4 : sz_sel;
    bool q_en = (sz_sel == 4);
    if (q_en) quad_ops++;

    // Base word index (aligned to even word for Q)
    int widx = q_en ? (int)((r & 0x6) * 2) : (int)(r & 0xF);
    int lane = (int)((r >> 4) & 0x7);
    // Align 85% of the time, force misalignment 15% of the time
    if (((r >> 8) % 20) >= 3) {
      if (size_code == 1) lane &= ~1;
      else if (size_code == 2) lane &= ~3;
      else if (size_code >= 3) lane = 0;
    }
    uint64_t addr = (uint64_t)(widx * 8 + lane);
    uint64_t old_lo = ref_m.mem[widx];
    uint64_t old_hi = ref_m.mem[(widx + 1) & 0xF];
    uint64_t old_shifted = old_lo >> (lane * 8);

    // 55% force compare-hit, 45% compare-miss
    bool want_hit = ((r >> 12) % 100) < 55;
    uint64_t exp_lo = want_hit ? old_shifted : (old_shifted ^ (1ULL << ((r >> 16) & 7)));
    uint64_t exp_hi = want_hit ? old_hi : (old_hi ^ 0x10001ULL);
    if (q_en && !want_hit && ((r >> 20) & 1)) {
      // Partial hit: lo matches, hi misses -> MUST produce ZERO write beats!
      exp_lo = old_lo;
      exp_hi = old_hi ^ 1ULL;
    }
    uint64_t swap_lo = xorshift64();
    uint64_t swap_hi = xorshift64();
    bool pmp_deny = (((r >> 24) % 37) == 0);
    bool inject_rd_fault = (((r >> 28) % 41) == 0);
    bool inject_wr_fault = (((r >> 32) % 43) == 0);

    // Issue request to both REF and DUT
    top->cas_req_id_raw_i   = t & 0xFF;
    top->cas_req_addr_i     = addr;
    top->cas_req_tval_i     = addr ^ 0x1000ULL;
    top->cas_req_size_i     = size_code;
    top->cas_req_swap_i     = swap_lo;
    top->cas_req_exp_i      = exp_lo;
    top->cas_q_en_i         = q_en ? 1 : 0;
    top->cas_req_swap_hi_i  = swap_hi;
    top->cas_req_exp_hi_i   = exp_hi;
    top->cas_req_aq_i       = (r >> 36) & 1;
    top->cas_req_rl_i       = (r >> 37) & 1;
    top->cas_req_pmp_deny_i = pmp_deny ? 1 : 0;
    top->ref_cas_req_valid_i = 1;
    top->dut_cas_req_valid_i = 1;
    top->ref_cas_rsp_ready_i = 0;
    top->dut_cas_rsp_ready_i = 0;

    ref_m.pending = dut_m.pending = false;
    ref_m.writes = dut_m.writes = 0;
    ref_m.reads = dut_m.reads = 0;
    ref_m.lock_seen_high = dut_m.lock_seen_high = false;
    ref_m.lock_dropped_mid_txn = dut_m.lock_dropped_mid_txn = false;

    bool ref_done = false, dut_done = false;
    bool ref_rsp_fault = false, dut_rsp_fault = false;
    bool ref_rsp_is_q = false, dut_rsp_is_q = false;
    uint64_t ref_rsp_cause = 0, dut_rsp_cause = 0;
    uint64_t ref_rsp_tval = 0, dut_rsp_tval = 0;
    uint64_t ref_rsp_data = 0, dut_rsp_data = 0;
    uint64_t ref_rsp_data_hi = 0, dut_rsp_data_hi = 0;

    for (int cyc = 0; cyc < 80 && !(ref_done && dut_done); ++cyc) {
      // Drive ready (with randomized stalls) and pending memory responses
      uint64_t sr = xorshift64();
      top->ref_cas_mem_req_ready_i = ((sr & 3) != 0) ? 1 : 0;
      top->dut_cas_mem_req_ready_i = (((sr >> 2) & 3) != 0) ? 1 : 0;
      top->ref_cas_mem_rsp_valid_i = ref_m.pending ? 1 : 0;
      top->ref_cas_mem_rsp_rdata_i = ref_m.rdata;
      top->ref_cas_mem_rsp_fault_i = ref_m.fault ? 1 : 0;

      top->dut_cas_mem_rsp_valid_i = dut_m.pending ? 1 : 0;
      top->dut_cas_mem_rsp_rdata_i = dut_m.rdata;
      top->dut_cas_mem_rsp_fault_i = dut_m.fault ? 1 : 0;

      top->eval();

      bool ref_acc_req = top->ref_cas_req_valid_i && top->ref_cas_req_ready_o;
      bool dut_acc_req = top->dut_cas_req_valid_i && top->dut_cas_req_ready_o;

      // Track memory handshakes before clock edge
      bool ref_take_mem_req = top->ref_cas_mem_req_valid_o && top->ref_cas_mem_req_ready_i;
      bool dut_take_mem_req = top->dut_cas_mem_req_valid_o && top->dut_cas_mem_req_ready_i;
      bool ref_take_mem_rsp = top->ref_cas_mem_rsp_valid_i && top->ref_cas_mem_rsp_ready_o;
      bool dut_take_mem_rsp = top->dut_cas_mem_rsp_valid_i && top->dut_cas_mem_rsp_ready_o;

      // Capture response if valid
      if (!ref_done && top->ref_cas_rsp_valid_o) {
        ref_done = true;
        ref_rsp_fault   = top->ref_cas_rsp_fault_o;
        ref_rsp_cause   = top->ref_cas_rsp_cause_o;
        ref_rsp_tval    = top->ref_cas_rsp_tval_o;
        ref_rsp_data    = top->ref_cas_rsp_data_o;
        ref_rsp_data_hi = top->ref_cas_rsp_data_hi_o;
        ref_rsp_is_q    = top->ref_cas_rsp_is_q_o;
        top->ref_cas_rsp_ready_i = 1;
      }
      if (!dut_done && top->dut_cas_rsp_valid_o) {
        dut_done = true;
        dut_rsp_fault   = top->dut_cas_rsp_fault_o;
        dut_rsp_cause   = top->dut_cas_rsp_cause_o;
        dut_rsp_tval    = top->dut_cas_rsp_tval_o;
        dut_rsp_data    = top->dut_cas_rsp_data_o;
        dut_rsp_data_hi = top->dut_cas_rsp_data_hi_o;
        dut_rsp_is_q    = top->dut_cas_rsp_is_q_o;
        top->dut_cas_rsp_ready_i = 1;
      }

      // Check lock continuity while txn is active (after first memory read until response)
      if (!dut_done && dut_m.reads > 0) {
        if (top->dut_cas_lock_o) dut_m.lock_seen_high = true;
        else if (dut_m.lock_seen_high) dut_m.lock_dropped_mid_txn = true;
      }

      auto handle_mem = [&](MemPort &mp, bool take_req, bool take_rsp,
                            bool we, uint64_t maddr, uint8_t wstrb, uint64_t wdata) {
        if (take_rsp) mp.pending = false;
        if (take_req) {
          size_t idx = (maddr >> 3) & 0xF;
          mp.pending = true;
          mp.is_we = we;
          if (!we) {
            mp.reads++;
            mp.fault = inject_rd_fault && (mp.reads == 1);
            mp.rdata = mp.fault ? 0ULL : mp.mem[idx];
          } else {
            mp.writes++;
            mp.fault = inject_wr_fault && (mp.writes == 1);
            if (!mp.fault) {
              uint64_t mask = 0;
              for (int b = 0; b < 8; ++b)
                if ((wstrb >> b) & 1) mask |= (0xFFULL << (b * 8));
              mp.mem[idx] = (mp.mem[idx] & ~mask) | (wdata & mask);
            }
            mp.rdata = 0;
          }
        }
      };

      handle_mem(ref_m, ref_take_mem_req, ref_take_mem_rsp,
                 top->ref_cas_mem_we_o, top->ref_cas_mem_addr_o,
                 top->ref_cas_mem_wstrb_o, top->ref_cas_mem_wdata_o);
      handle_mem(dut_m, dut_take_mem_req, dut_take_mem_rsp,
                 top->dut_cas_mem_we_o, top->dut_cas_mem_addr_o,
                 top->dut_cas_mem_wstrb_o, top->dut_cas_mem_wdata_o);

      tick(top);

      if (ref_acc_req) top->ref_cas_req_valid_i = 0;
      if (dut_acc_req) top->dut_cas_req_valid_i = 0;
      if (top->ref_cas_rsp_ready_i) top->ref_cas_rsp_ready_i = 0;
      if (top->dut_cas_rsp_ready_i) top->dut_cas_rsp_ready_i = 0;
    }

    if (!ref_done || !dut_done) {
      std::fprintf(stderr, "FAIL: timeout on txn %d (ref_done=%d dut_done=%d)\n", t, ref_done, dut_done);
      delete top;
      return 1;
    }
    if (dut_m.lock_dropped_mid_txn) {
      std::fprintf(stderr, "FAIL: cas_lock_o dropped mid-transaction on txn %d!\n", t);
      delete top;
      return 1;
    }
    if (ref_rsp_fault != dut_rsp_fault ||
        ref_rsp_cause != dut_rsp_cause ||
        ref_rsp_tval  != dut_rsp_tval  ||
        ref_rsp_data  != dut_rsp_data  ||
        ref_rsp_data_hi != dut_rsp_data_hi ||
        ref_rsp_is_q  != dut_rsp_is_q  ||
        ref_m.writes  != dut_m.writes  ||
        ref_m.mem     != dut_m.mem) {
      std::fprintf(stderr,
          "FAIL: txn %d mismatch (sz=%d addr=0x%llx q=%d)\n"
          "  REF: fault=%d cause=0x%llx data=0x%016llx hi=0x%016llx wr=%d\n"
          "  DUT: fault=%d cause=0x%llx data=0x%016llx hi=0x%016llx wr=%d\n",
          t, size_code, (unsigned long long)addr, (int)q_en,
          (int)ref_rsp_fault, (unsigned long long)ref_rsp_cause,
          (unsigned long long)ref_rsp_data, (unsigned long long)ref_rsp_data_hi, ref_m.writes,
          (int)dut_rsp_fault, (unsigned long long)dut_rsp_cause,
          (unsigned long long)dut_rsp_data, (unsigned long long)dut_rsp_data_hi, dut_m.writes);
      delete top;
      return 1;
    }
    if (ref_rsp_fault) faults++;
    else if (ref_m.writes > 0) hits++;
    else misses++;
  }

  std::printf(
      "PASS: w4_amo_unit_pipe240 100%% exact match vs canonical mosaic_amo_unit "
      "(%d txns: %d hits, %d misses, %d faults, %d quad-128b, 0 lock drops, 0 mismatches)!\n",
      N_TXNS, hits, misses, faults, quad_ops);
  delete top;
  return 0;
}
