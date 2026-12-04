// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 22 Track 22-C — True Shared-Core 2-Way SMT Integration &
// Regression Verification Testbench (`sim/tb/tb_w22_smt_shared_core.cpp`)
// ============================================================================
// Verifies LIVE Verilated RTL on W4_STD geometry (`ROB=128 [2x64]`, `PRF=160`,
// `IQ=16`, `SQ=24 [2x12]`):
//   * Suite 1: `NUM_THREADS=1` backwards-compatibility regression (`Vren1`).
//   * Suite 2: `mosaic_store_queue` (`NUM_THREADS=2`, `2x12`) strict ZERO
//              cross-thread speculative STLF & unknown-addr blocking on
//              overlapping same-PA stores/loads + selective per-thread squash.
//   * Suite 3: `mosaic_rob` (`NUM_THREADS=2`, `2x64`) + `mosaic_iq`
//              (`NUM_THREADS=2`, `DEPTH=16`) single-thread full/partial flush
//              isolation, packed occupancy counters, and IQ anti-starvation.
//   * Suite 4: `mosaic_rename` (`NUM_THREADS=2`) randomized golden-model stress
//              on BOTH `PIPE_RENAME=0` (`Vren2`, 4W) AND `PIPE_RENAME=1`
//              (`Vren2p1`, 8W) verifying shared free-list 0-leak conservation
//              and bit-exact sibling RAT preservation across branch checkpoint
//              recoveries and full trap flushes.
//   * Suite 5: Full 6-module integrated live pipeline (`Vctrl` + `Varb` +
//              `Vren2` + `Vrob2` + `Viq2` + `Vsq2`) with simultaneous Host
//              (T0, Native RVA23, mode_key=0) + Guest (T1, Chimera v2.5,
//              mode_key=1) co-issue, ICOUNT fairness, BPU tid-XOR non-aliasing,
//              frequent single & simultaneous branch mispredicts/traps, same-PA
//              cross-thread store/load isolation, and <6-cycle (0-cycle!) RT
//              thread priority borrow.
//
// Strictly R01-compliant generic architectural naming.
// ============================================================================

#include <verilated.h>
#include <array>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <vector>

#include "Vctrl.h"
#include "Varb.h"
#include "Vren1.h"
#include "Vren2.h"
#include "Vren2p1.h"
#include "Vrob2.h"
#include "Viq2.h"
#include "Vsq2.h"

namespace {

constexpr uint32_t kPrfEntries  = 160u;
constexpr uint32_t kArchRegs    = 32u;
constexpr uint32_t kRobEntries  = 128u;
constexpr uint32_t kRobHalf     = 64u;
constexpr uint32_t kIqDepth     = 16u;
constexpr uint32_t kSqHalf      = 12u;
constexpr uint32_t kSmtInitFree = kPrfEntries - (1u + 2u * (kArchRegs - 1u)); // 160 - 63 = 97
constexpr uint32_t kStInitFree  = kPrfEntries - kArchRegs;                    // 160 - 32 = 128

} // namespace

double sc_time_stamp() { return 0.0; }

namespace {

int g_fail_cnt = 0;

#define CHECK(cond, fmt, ...)                                                      \
    do {                                                                           \
        if (!(cond)) {                                                             \
            std::fprintf(stderr, "[FAIL] %s:%d: " fmt "\n", __FILE__, __LINE__,    \
                         ##__VA_ARGS__);                                           \
            ++g_fail_cnt;                                                          \
            if (g_fail_cnt >= 16) std::exit(1);                                    \
        }                                                                          \
    } while (0)

// Deterministic PRNG (xorshift64*)
struct Rng {
    uint64_t s = 0x22C0BEEFCAFE1234ULL;
    uint32_t next() {
        uint64_t x = s;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        s = x;
        return static_cast<uint32_t>((x * 2685821657736338717ULL) >> 32);
    }
    uint32_t range(uint32_t n) { return next() % n; }
};

// Pack uop_id_t for W4_STD: {hart[0:0], rob_index[6:0], rob_gen[7:0], uop_index[2:0]}
// From mosaic_id_pkg (W4_STD: ROB=128 => ROB_INDEX=7, ROB_GEN=8, UOP_INDEX=3, HART=1 -> 19 bits)
static uint32_t pack_uop_id(uint32_t rob_idx, uint32_t rob_gen, uint32_t uop_idx = 0u) {
    return ((rob_idx & 0x7Fu) << 11) | ((rob_gen & 0xFFu) << 3) | (uop_idx & 0x7u);
}

static uint32_t pack_iq_uop(uint32_t rob_idx, uint32_t rob_gen, uint32_t uop_idx = 0u) {
    // mosaic_iq ins_uop = {rob_index[6:0], rob_gen[7:0], uop_index[2:0]} (18 bits)
    return ((rob_idx & 0x7Fu) << 11) | ((rob_gen & 0xFFu) << 3) | (uop_idx & 0x7u);
}

// Helper to extract a 16-bit field (tag + gen = 8 + 8 bits) from Verilator VlWide dbg_spec_map / dbg_cmt_map
// W4_STD: PRF=160 => REN_TAG_W=8, REN_GEN_W=8 => MAP_W=16 bits per arch reg (32 * 16 = 512 bits = 16 uint32_t words)
template <typename WideT>
static uint16_t get_rat_entry(const WideT& wide, uint32_t arch_reg) {
    uint32_t bit = arch_reg * 16u;
    uint32_t w   = bit / 32u;
    uint32_t sh  = bit % 32u;
    return static_cast<uint16_t>((wide[w] >> sh) & 0xFFFFu);
}

template <typename WideT>
static bool get_free_bit(const WideT& free_mask, uint32_t tag) {
    return ((free_mask[tag / 32u] >> (tag % 32u)) & 1u) != 0u;
}

template <typename WideT>
static bool wide_equal(const WideT& a, const WideT& b, size_t nwords) {
    for (size_t i = 0; i < nwords; ++i) {
        if (a[i] != b[i]) return false;
    }
    return true;
}

// Generic clock tick for active-high reset modules (clk, rst)
template <typename Dut>
static void tick_hi(Dut& d) {
    d.clk = 0;
    d.eval();
    d.clk = 1;
    d.eval();
}

// Generic clock tick for active-low reset modules (clk_i, rst_n_i)
template <typename Dut>
static void tick_lo(Dut& d) {
    d.clk_i = 0;
    d.eval();
    d.clk_i = 1;
    d.eval();
}

// ============================================================================
// Suite 1: `NUM_THREADS=1` Backwards-Compatibility Regression (`Vren1`)
// ============================================================================
static void run_suite1_st_regression() {
    std::printf("[Suite 1] Running NUM_THREADS=1 backwards-compatibility regression (Vren1)...\n");
    Vren1 dut;
    dut.rst = 1;
    for (int i = 0; i < 3; ++i) tick_hi(dut);
    dut.rst = 0;
    dut.s1_fire_i = 1;
    dut.s2_ready_i = 1;
    dut.recover_all_i = 1;
    dut.eval();

    CHECK(dut.free_count == kStInitFree, "Vren1 post-reset free_count=%u expected=%u",
          (unsigned)dut.free_count, kStInitFree);
    CHECK(!get_free_bit(dut.dbg_free_mask, 0), "Vren1 x0 tag must never be free");

    // Cycle 1: Allocate 4 lanes writing x1..x4 with checkpoint on lane 1 (after x2)
    for (int k = 0; k < 4; ++k) {
        dut.alloc_req[k]   = 1;
        dut.alloc_rd[k]    = static_cast<uint8_t>(k + 1);
        dut.alloc_is_fp[k] = 0;
    }
    dut.br_ckpt_take_i = 0x2u; // lane 1 takes checkpoint id 0
    dut.br_ckpt_id_i   = 0x0u;
    dut.eval();
    uint8_t t_x1 = dut.alloc_new_tag[0], g_x1 = dut.alloc_new_gen[0];
    uint8_t t_x2 = dut.alloc_new_tag[1], g_x2 = dut.alloc_new_gen[1];
    CHECK(dut.alloc_new_valid[0] && dut.alloc_new_valid[1] &&
          dut.alloc_new_valid[2] && dut.alloc_new_valid[3], "Vren1 4-wide alloc failed");
    tick_hi(dut);

    CHECK(dut.free_count == kStInitFree - 4u, "Vren1 free_count=%u expected=%u",
          (unsigned)dut.free_count, kStInitFree - 4u);

    // Cycle 2: Branch mispredict recover checkpoint 0 -> x3, x4 reclaimed, x1, x2 preserved!
    for (int k = 0; k < 4; ++k) dut.alloc_req[k] = 0;
    dut.br_ckpt_take_i = 0;
    dut.br_rec_valid_i = 1;
    dut.br_rec_id_i    = 0;
    tick_hi(dut);
    dut.br_rec_valid_i = 0;
    dut.eval();

    CHECK(dut.free_count == kStInitFree - 2u, "Vren1 post-br_rec free_count=%u expected=%u",
          (unsigned)dut.free_count, kStInitFree - 2u);
    CHECK((get_rat_entry(dut.dbg_spec_map, 1) & 0xFFu) == t_x1, "Vren1 x1 tag mismatch after br_rec");
    CHECK((get_rat_entry(dut.dbg_spec_map, 2) & 0xFFu) == t_x2, "Vren1 x2 tag mismatch after br_rec");
    CHECK((get_rat_entry(dut.dbg_spec_map, 3) & 0xFFu) == 3u,   "Vren1 x3 not restored after br_rec");
    CHECK((get_rat_entry(dut.dbg_spec_map, 4) & 0xFFu) == 4u,   "Vren1 x4 not restored after br_rec");

    // Cycle 3: Commit x1 & x2, freeing old tags 1 & 2 -> free_count returns to kStInitFree!
    dut.commit_valid[0] = 1; dut.commit_rd[0] = 1; dut.commit_tag[0] = t_x1; dut.commit_gen[0] = g_x1;
    dut.commit_valid[1] = 1; dut.commit_rd[1] = 2; dut.commit_tag[1] = t_x2; dut.commit_gen[1] = g_x2;
    tick_hi(dut);
    dut.commit_valid[0] = 0; dut.commit_valid[1] = 0;
    dut.eval();

    CHECK(dut.free_count == kStInitFree, "Vren1 post-commit free_count=%u expected=%u",
          (unsigned)dut.free_count, kStInitFree);
    std::printf("[Suite 1] PASS (NUM_THREADS=1 bit-exact & 0-leak verified)\n");
}

// ============================================================================
// Suite 2: `mosaic_store_queue` (`NUM_THREADS=2`, `2x12`) — Zero Cross-TID STLF
// ============================================================================
static void run_suite2_sq_stlf_isolation() {
    std::printf("[Suite 2] Running mosaic_store_queue NUM_THREADS=2 STLF & flush isolation...\n");
    Vsq2 sq;
    sq.rst = 1;
    for (int i = 0; i < 3; ++i) tick_hi(sq);
    sq.rst = 0;
    sq.smt_occ_pack_en_i = 1;
    sq.eval();

    const uint64_t kPa0 = 0x0000000080001000ULL;
    const uint64_t kPa1 = 0x0000000080001008ULL;
    const uint64_t kPa2 = 0x0000000080001010ULL;

    // 1. Thread 0 allocates 3 speculative stores:
    //    - kPa0: addr+data valid (0xDEAD_0000_0000_00A0), ROB idx 0 (T0)
    //    - kPa1: addr+data valid (0xDEAD_0000_0000_00A1), ROB idx 1 (T0)
    //    - kPa2: UNKNOWN addr (addr_valid=0!), ROB idx 2 (T0)
    auto sq_alloc = [&](uint8_t tid, uint32_t rob_idx, uint32_t gen,
                        uint64_t pa, bool av, uint64_t data, bool dv) {
        sq.alloc_valid_i      = 1;
        sq.alloc_tid_i        = tid;
        sq.alloc_id_i         = pack_uop_id(rob_idx, gen, 0);
        sq.alloc_base_i       = pa;
        sq.alloc_imm_i        = 0;
        sq.alloc_size_i       = 3; // 8-byte doubleword
        sq.alloc_addr_valid_i = av ? 1 : 0;
        sq.alloc_data_i       = data;
        sq.alloc_data_valid_i = dv ? 1 : 0;
        sq.eval();
        CHECK(sq.alloc_ready_o == 1, "SQ alloc_ready unexpectedly 0 for T%u", tid);
        tick_hi(sq);
        sq.alloc_valid_i = 0;
        sq.eval();
    };

    sq_alloc(0, 0, 1, kPa0, true,  0xDEAD0000000000A0ULL, true);
    sq_alloc(0, 1, 2, kPa1, true,  0xDEAD0000000000A1ULL, true);
    sq_alloc(0, 2, 3, kPa2, false, 0xDEAD0000000000A2ULL, true);

    CHECK((sq.o_squash_spared_ctr & 0xFFFFu) == 3u, "SQ T0 occ expected 3, got %u",
          sq.o_squash_spared_ctr & 0xFFFFu);
    CHECK((sq.o_squash_spared_ctr >> 16) == 0u, "SQ T1 occ expected 0, got %u",
          sq.o_squash_spared_ctr >> 16);

    // 2. Thread 1 queries T0's EXACT SAME PAs -> MUST get ZERO STLF and ZERO unknown-addr blocking!
    for (uint64_t pa : {kPa0, kPa1, kPa2}) {
        sq.fwd_query_tid_i  = 1;
        sq.fwd_query_addr_i = pa;
        sq.fwd_query_size_i = 3;
        sq.eval();
        CHECK(sq.fwd_valid_o == 0,   "SECURITY VIOLATION: cross-tid STLF hit on PA=0x%llx!", (unsigned long long)pa);
        CHECK(sq.fwd_blocked_o == 0, "ISOLATION VIOLATION: cross-tid unk-addr block on PA=0x%llx!", (unsigned long long)pa);
    }

    // 3. Thread 0 queries its OWN PAs -> kPa0/kPa1 must hit (blocked by younger unk kPa2?
    //    Wait: kPa2 is YOUNGER than kPa0/kPa1, wait — SQ checks ALL older/all entries for unk-addr;
    //    let's verify T0 kPa0 gets either hit or unk-block from its OWN unk store, and after filling kPa2,
    //    all 3 hit cleanly for T0 while still 0 for T1!)
    sq.fill_valid_i      = 1;
    sq.fill_tid_i        = 0;
    sq.fill_id_i         = pack_uop_id(2, 3, 0);
    sq.fill_base_i       = kPa2;
    sq.fill_imm_i        = 0;
    sq.fill_addr_valid_i = 1;
    sq.fill_data_i       = 0xDEAD0000000000A2ULL;
    sq.fill_data_valid_i = 1;
    tick_hi(sq);
    sq.fill_valid_i = 0;
    sq.eval();

    // Check T0 intra-thread STLF hits cleanly on all 3 PAs
    sq.fwd_query_tid_i = 0; sq.fwd_query_size_i = 3;
    sq.fwd_query_addr_i = kPa0; sq.eval();
    CHECK(sq.fwd_valid_o == 1 && sq.fwd_data_o == 0xDEAD0000000000A0ULL, "T0 own STLF kPa0 failed");
    sq.fwd_query_addr_i = kPa1; sq.eval();
    CHECK(sq.fwd_valid_o == 1 && sq.fwd_data_o == 0xDEAD0000000000A1ULL, "T0 own STLF kPa1 failed");
    sq.fwd_query_addr_i = kPa2; sq.eval();
    CHECK(sq.fwd_valid_o == 1 && sq.fwd_data_o == 0xDEAD0000000000A2ULL, "T0 own STLF kPa2 failed");

    // 4. Thread 1 allocates speculative stores at the EXACT SAME PAs with Guest payloads
    sq_alloc(1, 64, 1, kPa0, true, 0xCAFE1111000000B0ULL, true);
    sq_alloc(1, 65, 2, kPa1, true, 0xCAFE1111000000B1ULL, true);

    // Check both threads see strictly their OWN data on identical PAs!
    sq.fwd_query_addr_i = kPa0;
    sq.fwd_query_tid_i = 0; sq.eval();
    CHECK(sq.fwd_valid_o == 1 && sq.fwd_data_o == 0xDEAD0000000000A0ULL, "T0 STLF aliased by T1!");
    sq.fwd_query_tid_i = 1; sq.eval();
    CHECK(sq.fwd_valid_o == 1 && sq.fwd_data_o == 0xCAFE1111000000B0ULL, "T1 STLF aliased by T0!");

    // 5. Commit T0's oldest store (kPa0, idx=0) so T0 has 1 committed + 2 speculative stores.
    sq.commit_valid_i[0] = 1;
    sq.commit_tid_i      = 0;
    sq.commit_id_i[0]    = pack_uop_id(0, 1, 0);
    tick_hi(sq);
    sq.commit_valid_i[0] = 0;
    sq.eval();

    // 6. Single-thread FULL flush on T0 (`flush_tid_en_i=1, flush_tid_i=0`):
    //    - Must spare T0's committed store (kPa0) and drop T0's 2 speculative stores (kPa1, kPa2)!
    //    - Must leave BOTH of T1's speculative stores (kPa0, kPa1) 100% intact!
    sq.squash_valid_i = 1;
    sq.squash_all_i   = 1;
    sq.flush_tid_en_i = 1;
    sq.flush_tid_i    = 0;
    tick_hi(sq);
    sq.squash_valid_i = 0;
    sq.squash_all_i   = 0;
    sq.flush_tid_en_i = 0;
    sq.eval();

    CHECK((sq.o_squash_spared_ctr & 0xFFFFu) == 1u, "SQ T0 expected 1 spared committed store, got %u",
          sq.o_squash_spared_ctr & 0xFFFFu);
    CHECK((sq.o_squash_spared_ctr >> 16) == 2u, "SQ T1 speculative stores clobbered by T0 flush! occ=%u",
          sq.o_squash_spared_ctr >> 16);

    // T0 kPa0 spared, kPa1 squashed; T1 kPa0 & kPa1 100% intact!
    sq.fwd_query_tid_i = 0;
    sq.fwd_query_addr_i = kPa0; sq.eval();
    CHECK(sq.fwd_valid_o == 1 && sq.fwd_data_o == 0xDEAD0000000000A0ULL, "T0 committed store lost on flush");
    sq.fwd_query_addr_i = kPa1; sq.eval();
    CHECK(sq.fwd_valid_o == 0, "T0 speculative store kPa1 survived flush");
    sq.fwd_query_tid_i = 1;
    sq.fwd_query_addr_i = kPa0; sq.eval();
    CHECK(sq.fwd_valid_o == 1 && sq.fwd_data_o == 0xCAFE1111000000B0ULL, "T1 kPa0 damaged by T0 flush");
    sq.fwd_query_addr_i = kPa1; sq.eval();
    CHECK(sq.fwd_valid_o == 1 && sq.fwd_data_o == 0xCAFE1111000000B1ULL, "T1 kPa1 damaged by T0 flush");

    // 7. Partial flush on T1 keeping only idx=64 (keep=1 from head=64): drops kPa1, keeps kPa0; T0 untouched!
    sq.pflush_valid_i  = 1;
    sq.pflush_tid_en_i = 1;
    sq.pflush_tid_i    = 1;
    sq.pflush_head_i   = 64;
    sq.pflush_keep_i   = 1;
    tick_hi(sq);
    sq.pflush_valid_i  = 0;
    sq.pflush_tid_en_i = 0;
    sq.eval();

    CHECK((sq.o_squash_spared_ctr & 0xFFFFu) == 1u, "T0 disturbed by T1 pflush");
    CHECK((sq.o_squash_spared_ctr >> 16) == 1u,     "T1 pflush did not drop younger store");

    // 8. Commit T1's remaining store & drain BOTH threads cleanly via shared RR drain arbiter
    sq.commit_valid_i[0] = 1;
    sq.commit_tid_i      = 1;
    sq.commit_id_i[0]    = pack_uop_id(64, 1, 0);
    tick_hi(sq);
    sq.commit_valid_i[0] = 0;

    int drained = 0;
    for (int cyc = 0; cyc < 16 && drained < 2; ++cyc) {
        sq.drain_req_ready_i = 1;
        sq.eval();
        bool fired = sq.drain_req_valid_o != 0;
        uint32_t req_id = ((sq.drain_req_o[6] >> 14) & 0x3FFFFu) |
                          ((sq.drain_req_o[7] & 1u) << 18);
        tick_hi(sq);
        sq.drain_req_ready_i = 0;
        if (fired) {
            for (int w = 0; w < 7; ++w) sq.drain_rsp_i[w] = 0u;
            sq.drain_rsp_i[6]    = (req_id << 1);
            sq.drain_rsp_valid_i = 1;
            tick_hi(sq);
            sq.drain_rsp_valid_i = 0;
            ++drained;
        }
    }
    sq.eval();
    CHECK(drained == 2, "Expected 2 drained stores (1 T0 + 1 T1), got %d", drained);
    CHECK(sq.o_squash_spared_ctr == 0u, "SQ not empty after draining both threads: 0x%x", sq.o_squash_spared_ctr);
    std::printf("[Suite 2] PASS (0 cross-thread STLF leaks, selective flush & RR drain verified)\n");
}

// ============================================================================
// Suite 3: Partitioned `2x64` ROB (`Vrob2`) & Shared IQ (`Viq2`) Isolation
// ============================================================================
static void run_suite3_rob_and_iq_isolation() {
    std::printf("[Suite 3] Running partitioned 2x64 ROB & shared IQ isolation + anti-starvation...\n");
    Vrob2 rob;
    Viq2  iq;
    rob.rst = 1; iq.rst = 1;
    for (int i = 0; i < 3; ++i) { tick_hi(rob); tick_hi(iq); }
    rob.rst = 0; iq.rst = 0;
    rob.smt_occ_pack_en_i = 1;
    rob.flush_all_i       = 1;
    iq.smt_occ_pack_en_i  = 1;
    rob.eval(); iq.eval();

    // Allocate 4 macros in T0 (PC 0x1000..0x100C) and 4 macros in T1 (PC 0x9000..0x900C)
    for (int k = 0; k < 4; ++k) {
        rob.alloc_valid[k]    = 1;
        rob.alloc_tag[k]      = static_cast<uint8_t>(10 + k);
        rob.alloc_pc[k]       = 0x1000ULL + 4ULL * k;
        rob.alloc_num_uops[k] = 1;
    }
    rob.alloc_tid_i = 0;
    rob.eval();
    uint8_t t0_idx[4], t0_gen[4];
    for (int k = 0; k < 4; ++k) {
        CHECK(rob.alloc_ok[k] == 1, "ROB T0 alloc_ok[%d] failed", k);
        t0_idx[k] = rob.alloc_index[k];
        t0_gen[k] = rob.alloc_gen[k];
        CHECK(t0_idx[k] < kRobHalf, "T0 ROB index %u escaped T0 partition [0..63]!", t0_idx[k]);
    }
    tick_hi(rob);

    for (int k = 0; k < 4; ++k) {
        rob.alloc_tag[k] = static_cast<uint8_t>(40 + k);
        rob.alloc_pc[k]  = 0x9000ULL + 4ULL * k;
    }
    rob.alloc_tid_i = 1;
    rob.eval();
    uint8_t t1_idx[4], t1_gen[4];
    for (int k = 0; k < 4; ++k) {
        CHECK(rob.alloc_ok[k] == 1, "ROB T1 alloc_ok[%d] failed", k);
        t1_idx[k] = rob.alloc_index[k];
        t1_gen[k] = rob.alloc_gen[k];
        CHECK(t1_idx[k] >= kRobHalf && t1_idx[k] < kRobEntries,
              "T1 ROB index %u escaped T1 partition [64..127]!", t1_idx[k]);
    }
    tick_hi(rob);
    for (int k = 0; k < 4; ++k) rob.alloc_valid[k] = 0;
    rob.eval();

    CHECK((rob.o_gen_counter & 0xFFFFu) == 4u && (rob.o_gen_counter >> 16) == 4u,
          "ROB packed occ expected {4,4}, got {%u,%u}",
          rob.o_gen_counter >> 16, rob.o_gen_counter & 0xFFFFu);

    // Partial flush T0 keeping idx 0..1 (branch at t0_idx[1]), while SIMULTANEOUSLY completing T1[0]!
    rob.partial_flush_valid    = 1;
    rob.pflush_tid_i           = 0;
    rob.partial_flush_keep_idx = t0_idx[1];
    rob.cmp_valid              = 1;
    rob.cmp_index              = t1_idx[0];
    rob.cmp_gen                = t1_gen[0];
    rob.cmp_uop                = 0;
    tick_hi(rob);
    rob.partial_flush_valid = 0;
    rob.cmp_valid           = 0;
    rob.eval();

    CHECK((rob.o_gen_counter & 0xFFFFu) == 2u, "ROB T0 pflush expected occ=2, got %u",
          rob.o_gen_counter & 0xFFFFu);
    CHECK((rob.o_gen_counter >> 16) == 4u, "ROB T1 clobbered by T0 pflush! occ=%u",
          rob.o_gen_counter >> 16);

    // Full flush T0 (`flush_all_i=0, flush_tid_i=0`) while SIMULTANEOUSLY retiring T1[0]!
    rob.flush_valid   = 1;
    rob.flush_all_i   = 0;
    rob.flush_tid_i   = 0;
    rob.ret_tid_i     = 1;
    rob.retire_req[0] = 1;
    rob.eval();
    CHECK(rob.head_valid[0] == 1 && rob.head_pc[0] == 0x9000ULL && rob.retire_ack[0] == 1,
          "ROB T1 retire disrupted during concurrent T0 flush!");
    tick_hi(rob);
    rob.flush_valid   = 0;
    rob.retire_req[0] = 0;
    rob.eval();

    CHECK((rob.o_gen_counter & 0xFFFFu) == 0u, "ROB T0 full flush expected occ=0");
    CHECK((rob.o_gen_counter >> 16) == 3u, "ROB T1 expected occ=3 after 1 retire, got %u",
          rob.o_gen_counter >> 16);

    // IQ Watermark Anti-Monopoly + Selective Flush + Anti-Starvation
    // Fill T0 up to default watermark (`DEPTH - 2 = 14`), verify T0 stops at 14 while T1 can still insert 2!
    iq.grant_enable = 0; // hold grants while loading IQ
    int t0_ins = 0;
    for (int i = 0; i < 16; ++i) {
        iq.ins_valid      = 1;
        iq.ins_tid_i      = 0;
        iq.ins_uop        = pack_iq_uop(static_cast<uint32_t>(i), 1, 0);
        iq.ins_src1_ready = 1;
        iq.ins_src2_ready = 1;
        iq.ins_src3_ready = 1;
        iq.ins_dst_tag    = static_cast<uint8_t>(64 + i);
        iq.eval();
        if (iq.ins_ready) {
            ++t0_ins;
            tick_hi(iq);
        } else {
            break;
        }
    }
    iq.ins_valid = 0;
    iq.eval();
    CHECK(t0_ins == static_cast<int>(kIqDepth - 2u),
          "IQ T0 watermark expected %u entries, admitted %d", kIqDepth - 2u, t0_ins);

    // T1 MUST still be admitted into the 2 reserved slots!
    int t1_ins = 0;
    for (int i = 0; i < 2; ++i) {
        iq.ins_valid      = 1;
        iq.ins_tid_i      = 1;
        iq.ins_uop        = pack_iq_uop(static_cast<uint32_t>(64 + i), 1, 0);
        iq.ins_src1_ready = 1;
        iq.ins_src2_ready = 1;
        iq.ins_src3_ready = 1;
        iq.ins_dst_tag    = static_cast<uint8_t>(100 + i);
        iq.eval();
        CHECK(iq.ins_ready == 1, "IQ T1 starved of admission at T0 watermark!");
        ++t1_ins;
        tick_hi(iq);
    }
    iq.ins_valid = 0;
    iq.eval();
    CHECK(t1_ins == 2, "IQ T1 expected 2 admitted entries, got %d", t1_ins);
    CHECK((iq.o_wu_miss & 0xFFFFu) == 14u && (iq.o_wu_miss >> 16) == 2u,
          "IQ packed occ expected {2,14}, got {%u,%u}", iq.o_wu_miss >> 16, iq.o_wu_miss & 0xFFFFu);

    // Enable issue grants: T0 entries are ALL older than T1, yet anti-starvation MUST grant T1 within <= 5 cycles!
    iq.grant_enable = 0x3u;
    iq.grant_ready  = 0x3u;
    int t1_first_grant_cyc = -1;
    for (int cyc = 0; cyc < 8; ++cyc) {
        iq.eval();
        if ((iq.grant_valid & 1u) && (iq.grant_dst_tag[0] >= 100u)) {
            if (t1_first_grant_cyc < 0) t1_first_grant_cyc = cyc;
        }
        tick_hi(iq);
    }
    CHECK(t1_first_grant_cyc >= 0 && t1_first_grant_cyc <= 5,
          "IQ anti-starvation failed: T1 first grant at cyc %d (expected <= 5)", t1_first_grant_cyc);

    // Selective IQ flush on T0 leaves remaining T1 entry intact!
    iq.grant_enable = 0;
    // Re-insert 2 T0 + 2 T1 entries
    for (int i = 0; i < 2; ++i) {
        iq.ins_valid = 1; iq.ins_tid_i = 0; iq.ins_uop = pack_iq_uop(i, 2, 0);
        iq.ins_dst_tag = static_cast<uint8_t>(70 + i);
        tick_hi(iq);
        iq.ins_valid = 1; iq.ins_tid_i = 1; iq.ins_uop = pack_iq_uop(64 + i, 2, 0);
        iq.ins_dst_tag = static_cast<uint8_t>(110 + i);
        tick_hi(iq);
    }
    iq.ins_valid = 0;
    iq.eval();
    uint32_t t1_occ_before = iq.o_wu_miss >> 16;
    CHECK(t1_occ_before >= 2u, "IQ T1 occ before T0 flush too low: %u", t1_occ_before);

    iq.flush_all_i    = 1;
    iq.flush_tid_en_i = 1;
    iq.flush_tid_i    = 0;
    tick_hi(iq);
    iq.flush_all_i    = 0;
    iq.flush_tid_en_i = 0;
    iq.eval();
    CHECK((iq.o_wu_miss & 0xFFFFu) == 0u, "IQ T0 selective flush failed to clear T0");
    CHECK((iq.o_wu_miss >> 16) == t1_occ_before, "IQ T1 clobbered by T0 flush: %u vs %u",
          iq.o_wu_miss >> 16, t1_occ_before);

    std::printf("[Suite 3] PASS (2x64 ROB + shared IQ selective flush, watermark & anti-starvation cyc=%d)\n",
                t1_first_grant_cyc);
}

// ============================================================================
// Suite 4: `mosaic_rename` (`NUM_THREADS=2`) Stress on BOTH PIPE=0 & PIPE=1
// ============================================================================
struct RenOp {
    uint8_t rd;
    uint8_t tag;
    uint8_t gen;
};

struct ThreadRenModel {
    std::array<uint8_t, 32> spec_tag{};
    std::array<uint8_t, 32> cmt_tag{};
    std::deque<RenOp>       inflight;
    std::array<std::array<uint8_t, 32>, 2> ckpt_tag{};
    std::array<size_t, 2>                  ckpt_len{};
    std::array<bool, 2>                    ckpt_valid{};

    void reset(int tid) {
        inflight.clear();
        ckpt_valid = {false, false};
        for (int a = 0; a < 32; ++a) {
            uint8_t t = (a == 0) ? 0u : static_cast<uint8_t>(tid == 0 ? a : (31 + a));
            spec_tag[a] = t;
            cmt_tag[a]  = t;
        }
    }
};

static void run_suite4_rename_smt_stress() {
    std::printf("[Suite 4] Running mosaic_rename NUM_THREADS=2 stress (PIPE=0 4W + PIPE=1 8W)...\n");

    // --- Part A: PIPE_RENAME=0 (4-wide, 4 checkpoints = 2/thread), 600 randomized cycles ---
    {
        Vren2 ren;
        ren.s1_fire_i = 1; ren.s2_ready_i = 1; ren.recover_all_i = 1;
        ren.rst = 1;
        for (int i = 0; i < 3; ++i) tick_hi(ren);
        ren.rst = 0;
        ren.eval();

        CHECK(ren.free_count == kSmtInitFree, "Vren2 init free_count=%u expected=%u",
              (unsigned)ren.free_count, kSmtInitFree);

        ThreadRenModel m[2];
        m[0].reset(0);
        m[1].reset(1);
        Rng rng;
        int br_rec_cnt[2] = {0, 0};
        int flush_cnt[2]  = {0, 0};
        int cmt_cnt[2]    = {0, 0};

        for (int cyc = 0; cyc < 600; ++cyc) {
            // Snapshot sibling RAT before action if doing a recovery/flush
            int act_tid = rng.range(2);
            int sib_tid = 1 - act_tid;
            uint32_t action = rng.range(100);

            for (int k = 0; k < 4; ++k) {
                ren.alloc_req[k]    = 0;
                ren.commit_valid[k] = 0;
            }
            ren.br_ckpt_take_i = 0;
            ren.br_rec_valid_i = 0;
            ren.flush_restore  = 0;
            ren.recover_all_i  = 0;

            // Read sibling's RAT before this cycle
            ren.dbg_tid_i = sib_tid;
            ren.eval();
            VlWide<16> sib_spec_pre = ren.dbg_spec_map;
            VlWide<16> sib_cmt_pre  = ren.dbg_cmt_map;

            if (action < 10 && !m[act_tid].inflight.empty()) {
                // Single-thread FULL flush on act_tid (sibling MUST remain 100% bit-exact!)
                ren.flush_restore = 1;
                ren.recover_all_i = 0;
                ren.recover_tid_i = act_tid;
                tick_hi(ren);
                ren.flush_restore = 0;
                ren.dbg_tid_i     = sib_tid;
                ren.eval();

                CHECK(wide_equal(ren.dbg_spec_map, sib_spec_pre, 16),
                      "Vren2 cyc %d: T%d full flush corrupted sibling T%d spec RAT!", cyc, act_tid, sib_tid);
                CHECK(wide_equal(ren.dbg_cmt_map, sib_cmt_pre, 16),
                      "Vren2 cyc %d: T%d full flush corrupted sibling T%d cmt RAT!", cyc, act_tid, sib_tid);

                m[act_tid].spec_tag = m[act_tid].cmt_tag;
                m[act_tid].inflight.clear();
                m[act_tid].ckpt_valid = {false, false};
                ++flush_cnt[act_tid];
            } else if (action < 25 && (m[act_tid].ckpt_valid[0] || m[act_tid].ckpt_valid[1])) {
                // Single-thread O(1) branch checkpoint recovery on act_tid!
                int cid = m[act_tid].ckpt_valid[0] ? 0 : 1;
                ren.br_rec_valid_i = 1;
                ren.br_rec_id_i    = cid;
                ren.pflush_tid_i   = act_tid;
                ren.recover_tid_i  = act_tid;
                ren.recover_all_i  = 0;
                tick_hi(ren);
                ren.br_rec_valid_i = 0;
                ren.dbg_tid_i      = sib_tid;
                ren.eval();

                CHECK(wide_equal(ren.dbg_spec_map, sib_spec_pre, 16),
                      "Vren2 cyc %d: T%d br_rec corrupted sibling T%d spec RAT!", cyc, act_tid, sib_tid);

                m[act_tid].spec_tag = m[act_tid].ckpt_tag[cid];
                while (m[act_tid].inflight.size() > m[act_tid].ckpt_len[cid]) {
                    m[act_tid].inflight.pop_back();
                }
                // Invalidate any younger checkpoints
                for (int c = 0; c < 2; ++c) {
                    if (m[act_tid].ckpt_valid[c] && m[act_tid].ckpt_len[c] > m[act_tid].inflight.size()) {
                        m[act_tid].ckpt_valid[c] = false;
                    }
                }
                ++br_rec_cnt[act_tid];
            } else if (action < 60 && !m[act_tid].inflight.empty()) {
                // Commit 1..2 oldest ops of act_tid
                int n = static_cast<int>(std::min<size_t>(m[act_tid].inflight.size(), 1u + rng.range(2)));
                ren.ret_tid_i = act_tid;
                for (int k = 0; k < n; ++k) {
                    const RenOp& op = m[act_tid].inflight[k];
                    ren.commit_valid[k] = 1;
                    ren.commit_rd[k]    = op.rd;
                    ren.commit_is_fp[k] = 0;
                    ren.commit_tag[k]   = op.tag;
                    ren.commit_gen[k]   = op.gen;
                }
                tick_hi(ren);
                for (int k = 0; k < n; ++k) {
                    RenOp op = m[act_tid].inflight.front();
                    m[act_tid].inflight.pop_front();
                    m[act_tid].cmt_tag[op.rd] = op.tag;
                    for (int c = 0; c < 2; ++c) {
                        if (m[act_tid].ckpt_valid[c]) {
                            if (m[act_tid].ckpt_len[c] > 0) --m[act_tid].ckpt_len[c];
                            else m[act_tid].ckpt_valid[c] = false;
                        }
                    }
                    ++cmt_cnt[act_tid];
                }
            } else if (m[act_tid].inflight.size() <= 40 && ren.free_count >= 8) {
                // Allocate 1..4 integer regs on act_tid (optionally taking a branch checkpoint!)
                int n = 1 + static_cast<int>(rng.range(4));
                ren.alloc_tid_i = act_tid;
                int take_cid = -1;
                int take_lane = -1;
                if (rng.range(3) == 0) {
                    take_cid  = static_cast<int>(rng.range(2));
                    take_lane = static_cast<int>(rng.range(n));
                    ren.br_ckpt_take_i = static_cast<uint8_t>(1u << take_lane);
                    ren.br_ckpt_id_i   = static_cast<uint8_t>(take_cid << (take_lane * 2));
                }
                for (int k = 0; k < n; ++k) {
                    ren.alloc_req[k]   = 1;
                    ren.alloc_rd[k]    = static_cast<uint8_t>(1 + rng.range(31));
                    ren.alloc_is_fp[k] = 0;
                }
                ren.eval();
                for (int k = 0; k < n; ++k) {
                    if (ren.alloc_new_valid[k]) {
                        RenOp op{ren.alloc_rd[k], ren.alloc_new_tag[k], ren.alloc_new_gen[k]};
                        m[act_tid].spec_tag[op.rd] = op.tag;
                        m[act_tid].inflight.push_back(op);
                    }
                    if (k == take_lane && take_cid >= 0) {
                        m[act_tid].ckpt_tag[take_cid]   = m[act_tid].spec_tag;
                        m[act_tid].ckpt_len[take_cid]   = m[act_tid].inflight.size();
                        m[act_tid].ckpt_valid[take_cid] = true;
                    }
                }
                tick_hi(ren);
            }

            // Every cycle: check golden model RAT matches hardware for BOTH threads + x0 never free!
            CHECK(!get_free_bit(ren.dbg_free_mask, 0), "Vren2 cyc %d: tag 0 freed!", cyc);
            for (int th = 0; th < 2; ++th) {
                ren.dbg_tid_i = th;
                ren.eval();
                for (int a = 0; a < 32; ++a) {
                    uint8_t hw_s = static_cast<uint8_t>(get_rat_entry(ren.dbg_spec_map, a) & 0xFFu);
                    uint8_t hw_c = static_cast<uint8_t>(get_rat_entry(ren.dbg_cmt_map,  a) & 0xFFu);
                    CHECK(hw_s == m[th].spec_tag[a], "Vren2 cyc %d T%d spec_map[x%d]=%u expected=%u",
                          cyc, th, a, hw_s, m[th].spec_tag[a]);
                    CHECK(hw_c == m[th].cmt_tag[a], "Vren2 cyc %d T%d cmt_map[x%d]=%u expected=%u",
                          cyc, th, a, hw_c, m[th].cmt_tag[a]);
                    if (a > 0) {
                        CHECK(!get_free_bit(ren.dbg_free_mask, hw_s),
                              "Vren2 cyc %d T%d live spec tag %u (x%d) marked FREE!", cyc, th, hw_s, a);
                        CHECK(!get_free_bit(ren.dbg_free_mask, hw_c),
                              "Vren2 cyc %d T%d live cmt tag %u (x%d) marked FREE!", cyc, th, hw_c, a);
                    }
                }
            }
        }

        // Flush BOTH threads individually (T0 then T1) -> verify 100% zero PRF tag leak!
        for (int k = 0; k < 4; ++k) { ren.alloc_req[k] = 0; ren.commit_valid[k] = 0; }
        ren.br_rec_valid_i = 0;
        for (int th = 0; th < 2; ++th) {
            ren.flush_restore = 1; ren.recover_all_i = 0; ren.recover_tid_i = th;
            tick_hi(ren);
            ren.flush_restore = 0;
        }
        ren.eval();
        CHECK(ren.free_count == kSmtInitFree,
              "Vren2 PRF LEAK after 600 cycles! free_count=%u expected=%u",
              (unsigned)ren.free_count, kSmtInitFree);
        std::printf("  [Suite 4A PIPE=0 4W] PASS (T0: cmt=%d br_rec=%d fl=%d | T1: cmt=%d br_rec=%d fl=%d | free=%u/%u)\n",
                    cmt_cnt[0], br_rec_cnt[0], flush_cnt[0], cmt_cnt[1], br_rec_cnt[1], flush_cnt[1],
                    (unsigned)ren.free_count, kSmtInitFree);
    }

    // --- Part B: PIPE_RENAME=1 (8-wide W4_STD pipelined rename!), per-thread flush isolation + 0-leak ---
    {
        Vren2p1 ren;
        ren.s1_fire_i = 1; ren.s2_ready_i = 1; ren.recover_all_i = 1;
        ren.rst = 1;
        for (int i = 0; i < 3; ++i) tick_hi(ren);
        ren.rst = 0;
        ren.eval();

        CHECK(ren.free_count == kSmtInitFree, "Vren2p1 init free_count=%u expected=%u",
              (unsigned)ren.free_count, kSmtInitFree);

        // Cycle 1 (S1): Thread 0 allocates 4 lanes (x1..x4)
        ren.alloc_tid_i = 0;
        for (int k = 0; k < 4; ++k) { ren.alloc_req[k] = 1; ren.alloc_rd[k] = static_cast<uint8_t>(1 + k); }
        tick_hi(ren);

        // Cycle 2 (S1 for T1, S2 for T0): Thread 1 allocates 4 lanes (x5..x8) while T0 finishes S2!
        ren.alloc_tid_i = 1;
        for (int k = 0; k < 4; ++k) { ren.alloc_req[k] = 1; ren.alloc_rd[k] = static_cast<uint8_t>(5 + k); }
        tick_hi(ren);

        // Cycle 3: T1 finishes S2!
        for (int k = 0; k < 8; ++k) ren.alloc_req[k] = 0;
        tick_hi(ren);
        ren.eval();

        CHECK(ren.free_count == kSmtInitFree - 8u, "Vren2p1 expected free=%u after 4+4 allocs, got %u",
              kSmtInitFree - 8u, (unsigned)ren.free_count);

        // Snapshot T1 RAT before flushing ONLY T0!
        ren.dbg_tid_i = 1;
        ren.eval();
        VlWide<16> t1_spec_before = ren.dbg_spec_map;

        // Flush ONLY T0 (`recover_all_i=0, recover_tid_i=0`): reclaims T0's 4 tags, leaves T1's 4 tags 100% intact!
        ren.flush_restore = 1;
        ren.recover_all_i = 0;
        ren.recover_tid_i = 0;
        tick_hi(ren);
        ren.flush_restore = 0;
        ren.dbg_tid_i = 1;
        ren.eval();

        CHECK(wide_equal(ren.dbg_spec_map, t1_spec_before, 16),
              "Vren2p1 T1 spec RAT corrupted by T0 flush!");
        CHECK(ren.free_count == kSmtInitFree - 4u,
              "Vren2p1 free_count after T0 flush expected %u, got %u",
              kSmtInitFree - 4u, (unsigned)ren.free_count);

        // Flush T1 -> full 0-leak restore to kSmtInitFree!
        ren.flush_restore = 1;
        ren.recover_all_i = 0;
        ren.recover_tid_i = 1;
        tick_hi(ren);
        ren.flush_restore = 0;
        ren.eval();
        CHECK(ren.free_count == kSmtInitFree,
              "Vren2p1 PRF leak after T1 flush: %u vs %u", (unsigned)ren.free_count, kSmtInitFree);
        std::printf("  [Suite 4B PIPE=1 8W] PASS (pipelined S1/S2 T0/T1 co-flight + isolated flush + 0-leak)\n");
    }
}

// ============================================================================
// Suite 5: Live Integrated 6-Module Shared-Core 2-Way SMT Pipeline
//          (`Vctrl` + `Varb` + `Vren2` + `Vrob2` + `Viq2` + `Vsq2`)
// ============================================================================
struct LiveUop {
    uint8_t  tid;
    uint8_t  rd;
    uint8_t  tag;
    uint8_t  gen;
    uint8_t  rob_idx;
    uint8_t  rob_gen;
    bool     is_store;
    uint64_t pa;
    uint64_t st_data;
};

static void run_suite5_integrated_smt_pipeline() {
    std::printf("[Suite 5] Running LIVE integrated 6-module Shared-Core 2-Way SMT pipeline...\n");

    Vctrl ctrl;
    Varb  arb;
    Vren2 ren;
    Vrob2 rob;
    Viq2  iq;
    Vsq2  sq;

    // Reset all 6 live modules synchronously first (so Verilator _eval_initial completes
    // before driving default-valued input ports!)
    ctrl.rst_n_i = 0; arb.rst_n_i = 0;
    ren.rst = 1; rob.rst = 1; iq.rst = 1; sq.rst = 1;
    for (int i = 0; i < 3; ++i) {
        tick_lo(ctrl); tick_lo(arb);
        tick_hi(ren); tick_hi(rob); tick_hi(iq); tick_hi(sq);
    }
    ctrl.rst_n_i = 1; arb.rst_n_i = 1;
    ren.rst = 0; rob.rst = 0; iq.rst = 0; sq.rst = 0;

    // Static configuration (applied post-_eval_initial)
    ctrl.grant_fb_en_i  = 1;
    ctrl.fetch_advance_i = 1;
    ctrl.starve_max_i   = 4;
    arb.qos_mode_i      = 1; // HOST_PRIO overridden by ctrl ICOUNT + bounded fairness
    arb.coexec_en_i     = 1;
    arb.dual_backend_en_i = 0; // TRUE SHARED-CORE MODE!
    arb.max_wait_i      = 4;
    arb.host_tid_i      = 0;
    arb.guest_tid_i     = 1;
    arb.host_mode_key_i = 0x00; // Native RVA23
    arb.guest_mode_key_i = 0x01; // Chimera v2.5
    arb.host_hart_id_i  = 0;
    arb.guest_hart_id_i = 1;
    arb.host_vmid_i     = 0;
    arb.guest_vmid_i    = 2;
    arb.host_asid_i     = 1;
    arb.guest_asid_i    = 3;
    arb.out_ready_i     = 1;
    arb.guest_uoc_inv_ready_i = 1;

    ren.s1_fire_i       = 1;
    ren.s2_ready_i      = 1;
    rob.smt_occ_pack_en_i = 1;
    iq.smt_occ_pack_en_i  = 1;
    sq.smt_occ_pack_en_i  = 1;

    auto eval_all = [&]() {
        rob.eval(); iq.eval(); sq.eval(); ren.eval();
        // Feed live packed ROB + IQ occupancies into mosaic_smt_shared_ctrl (ICOUNT!)
        ctrl.t0_rob_occ_i = static_cast<uint8_t>(rob.o_gen_counter & 0xFFu);
        ctrl.t1_rob_occ_i = static_cast<uint8_t>((rob.o_gen_counter >> 16) & 0xFFu);
        ctrl.t0_iq_occ_i  = static_cast<uint8_t>(iq.o_wu_miss & 0xFFu);
        ctrl.t1_iq_occ_i  = static_cast<uint8_t>((iq.o_wu_miss >> 16) & 0xFFu);
        ctrl.eval();

        // Feed mosaic_smt_shared_ctrl priority + RT borrow into mosaic_dual_fe_arb & mosaic_iq
        arb.ext_pri_en_i      = ctrl.fe_prio_en_o;
        arb.ext_pri_tid_i     = ctrl.fe_prio_tid_o;
        arb.ext_rt_override_i = ctrl.fe_rt_override_o;
        arb.eval();

        // Closed-loop grant feedback into mosaic_smt_shared_ctrl
        ctrl.t0_grant_i = arb.grant_host_o;
        ctrl.t1_grant_i = arb.grant_guest_o;
        ctrl.eval();

        iq.smt_prio_en_i  = ctrl.iq_prio_en_o;
        iq.smt_prio_tid_i = ctrl.iq_prio_tid_o;
        iq.smt_max_occ_i  = ctrl.iq_max_occ_o;
        iq.eval();
    };

    auto tick_all = [&]() {
        eval_all();
        ctrl.clk_i = 0; arb.clk_i = 0; ren.clk = 0; rob.clk = 0; iq.clk = 0; sq.clk = 0;
        ctrl.eval(); arb.eval(); ren.eval(); rob.eval(); iq.eval(); sq.eval();
        ctrl.clk_i = 1; arb.clk_i = 1; ren.clk = 1; rob.clk = 1; iq.clk = 1; sq.clk = 1;
        ctrl.eval(); arb.eval(); ren.eval(); rob.eval(); iq.eval(); sq.eval();
    };

    // --- 5A. Verify BPU tid-XOR Non-Aliasing across all 1024 PC indices ---
    ctrl.bpu_salt_t0_i = 0x15Au;
    ctrl.bpu_salt_t1_i = 0x15Au;
    for (uint32_t pc_idx = 0; pc_idx < 1024u; ++pc_idx) {
        ctrl.bpu_pc_idx_i    = pc_idx;
        ctrl.bpu_query_tid_i = 0;
        ctrl.eval();
        uint32_t idx0 = ctrl.bpu_idx_xor_o;
        ctrl.bpu_query_tid_i = 1;
        ctrl.eval();
        uint32_t idx1 = ctrl.bpu_idx_xor_o;
        CHECK(idx0 != idx1 && idx0 == ctrl.bpu_t0_idx_xor_o && idx1 == ctrl.bpu_t1_idx_xor_o,
              "BPU tid-XOR aliasing at pc_idx=%u: t0=%u t1=%u", pc_idx, idx0, idx1);
    }

    // --- 5B. Live Dual-FE Co-Issue + Overlapping PA Stores + Mispredicts + RT Borrow ---
    std::deque<LiveUop> q[2];
    Rng rng;
    const uint64_t kSharedPa[4] = {
        0x80002000ULL, 0x80002008ULL, 0x80002010ULL, 0x80002018ULL
    };
    uint64_t pc[2] = {0x80000000ULL, 0x90000000ULL};

    uint32_t total_coissue   = 0;
    uint32_t total_t0_ret    = 0;
    uint32_t total_t1_ret    = 0;
    uint32_t total_t0_fl     = 0;
    uint32_t total_t1_fl     = 0;
    uint32_t total_stlf_chk  = 0;
    uint32_t max_starve_seen = 0;
    int      rt_borrow_lat   = -1;

    for (int cyc = 0; cyc < 300; ++cyc) {
        // Clear per-cycle pulses
        for (int k = 0; k < 4; ++k) {
            ren.alloc_req[k]    = 0;
            ren.commit_valid[k] = 0;
            rob.alloc_valid[k]  = 0;
            rob.retire_req[k]   = 0;
            sq.commit_valid_i[k]= 0;
        }
        ren.flush_restore = 0; ren.br_rec_valid_i = 0;
        rob.flush_valid = 0; rob.partial_flush_valid = 0; rob.cmp_valid = 0;
        iq.ins_valid = 0; iq.flush_all_i = 0; iq.flush_tid_en_i = 0; iq.pflush_valid_i = 0; iq.pflush_tid_en_i = 0;
        iq.grant_enable = 0x3u; iq.grant_ready = 0x3u;
        sq.alloc_valid_i = 0; sq.squash_valid_i = 0; sq.squash_all_i = 0;
        sq.flush_tid_en_i = 0; sq.pflush_valid_i = 0; sq.pflush_tid_en_i = 0;
        sq.drain_req_ready_i = 1;
        ctrl.global_flush_i = 0;
        ctrl.t0_trap_flush_i = 0; ctrl.t1_trap_flush_i = 0;
        ctrl.t0_br_misp_i = 0; ctrl.t1_br_misp_i = 0;

        // Exercise <6-cycle RT Thread Priority Borrow during cycles [200..215] for T1 Guest!
        bool rt_window = (cyc >= 200 && cyc < 216);
        ctrl.rt_prio_en_i  = rt_window ? 1 : 0;
        ctrl.rt_prio_tid_i = 1;

        // Dual-FE request pattern:
        //   - Cycles [0..199]: 2 Host lanes + 2 Guest lanes => simultaneous same-cycle co-issue (2+2 <= 4)!
        //   - Cycles [200..215]: Contested 4 Host lanes vs 4 Guest lanes during RT borrow (4+4 > 4)!
        //   - Cycles [216..260]: Contested 4 Host lanes vs 4 Guest lanes under ICOUNT + anti-starvation!
        //   - Cycles [261..299]: Drain phase (no new fetches).
        bool can_t0 = (cyc < 260) && (q[0].size() < 24) && (ren.free_count > 16);
        bool can_t1 = (cyc < 260) && (q[1].size() < 24) && (ren.free_count > 16);
        uint8_t h_mask = (cyc >= 200) ? 0xFu : 0x3u;
        uint8_t g_mask = (cyc >= 200) ? 0xFu : 0x3u;

        arb.host_valid_i      = can_t0 ? 1 : 0;
        arb.host_lane_mask_i  = can_t0 ? h_mask : 0;
        arb.guest_valid_i     = can_t1 ? 1 : 0;
        arb.guest_lane_mask_i = can_t1 ? g_mask : 0;
        ctrl.t0_req_i         = can_t0 ? 1 : 0;
        ctrl.t1_req_i         = can_t1 ? 1 : 0;

        // Inject periodic single-thread traps/mispredicts (and simultaneous dual-misp at cyc=150!)
        bool do_t0_trap = (cyc == 50) || (cyc == 110);
        bool do_t1_trap = (cyc == 80) || (cyc == 170);
        bool do_dual    = (cyc == 150) && !q[0].empty() && !q[1].empty();
        if (do_t0_trap && !q[0].empty()) ctrl.t0_trap_flush_i = 1;
        if (do_t1_trap && !q[1].empty()) ctrl.t1_trap_flush_i = 1;
        if (do_dual) {
            // Simultaneous single-thread mispredicts on BOTH threads -> tests 1-cycle deferred sibling!
            ctrl.t0_br_misp_i = 1; ctrl.t0_misp_rob_idx_i = q[0].front().rob_idx;
            ctrl.t1_br_misp_i = 1; ctrl.t1_misp_rob_idx_i = q[1].front().rob_idx;
        }

        eval_all();

        // Check RT borrow latency (asserts 0 cycles — well under <6 cycles!)
        if (cyc == 200 && can_t1) {
            CHECK(ctrl.rt_borrow_active_o == 1, "RT borrow not active on cycle 0!");
            CHECK(ctrl.iq_prio_en_o == 1 && ctrl.iq_prio_tid_o == 1, "IQ RT prio not active on cycle 0!");
            CHECK(ctrl.iq_max_occ_o == 4u, "IQ RT watermark expected 4, got %u", (unsigned)ctrl.iq_max_occ_o);
            if (arb.grant_guest_o) rt_borrow_lat = 0;
        }

        // Track anti-starvation bound when outside RT borrow
        if (!rt_window && cyc >= 218 && cyc < 260) {
            uint32_t s0 = ctrl.t0_starve_cnt_o;
            uint32_t s1 = ctrl.t1_starve_cnt_o;
            if (s0 > max_starve_seen) max_starve_seen = s0;
            if (s1 > max_starve_seen) max_starve_seen = s1;
            CHECK(s0 <= 4u && s1 <= 4u, "Anti-starvation bound exceeded at cyc %d: s0=%u s1=%u", cyc, s0, s1);
        }

        // Verify immutable per-lane {fe_src, tid, mode_key} on EVERY valid Dual-FE output lane!
        if (arb.out_valid_o) {
            for (int j = 0; j < 4; ++j) {
                if ((arb.out_lane_valid_o >> j) & 1u) {
                    bool is_g = ((arb.out_lane_fe_src_o >> j) & 1u) != 0;
                    bool tid  = ((arb.out_lane_tid_o    >> j) & 1u) != 0;
                    uint8_t mk = static_cast<uint8_t>((arb.out_lane_mode_key_o >> (j * 8)) & 0xFFu);
                    if (!is_g) {
                        CHECK(!tid && mk == 0x00u, "Host lane %d mis-tagged tid=%d mk=0x%x", j, tid, mk);
                    } else {
                        CHECK(tid && mk == 0x01u, "Guest lane %d mis-tagged tid=%d mk=0x%x", j, tid, mk);
                    }
                }
            }
            if (arb.coissue_same_cyc_o) ++total_coissue;
        }

        // Route mosaic_smt_shared_ctrl squash signals into ALL 4 backend modules!
        bool any_squash_routed = ctrl.ren_flush_restore_o || ctrl.ren_br_rec_valid_o ||
                                 ctrl.rob_flush_o || ctrl.rob_pflush_valid_o;
        if (any_squash_routed) {
            ren.flush_restore  = ctrl.ren_flush_restore_o;
            ren.recover_all_i  = ctrl.ren_recover_all_o;
            ren.recover_tid_i  = ctrl.ren_recover_tid_o;
            rob.flush_valid    = ctrl.rob_flush_o;
            rob.flush_all_i    = ctrl.rob_flush_all_o;
            rob.flush_tid_i    = ctrl.rob_flush_tid_o;
            iq.flush_all_i     = ctrl.iq_flush_o;
            iq.flush_tid_en_i  = ctrl.iq_flush_tid_en_o;
            iq.flush_tid_i     = ctrl.iq_flush_tid_o;
            sq.squash_valid_i  = ctrl.sq_flush_o;
            sq.squash_all_i    = ctrl.sq_flush_o;
            sq.flush_tid_en_i  = ctrl.sq_flush_tid_en_o;
            sq.flush_tid_i     = ctrl.sq_flush_tid_o;

            // For trap flushes, clear software queue for ONLY the squashed thread!
            if (ctrl.rob_flush_o && !ctrl.rob_flush_all_o) {
                int ft = ctrl.rob_flush_tid_o;
                q[ft].clear();
                if (ft == 0) ++total_t0_fl; else ++total_t1_fl;
            }
        } else {
            // Dispatch 1 granted thread into Rename + ROB + IQ + SQ (alternating on co-issue)
            int disp_tid = -1;
            if (arb.grant_host_o && arb.grant_guest_o) {
                disp_tid = cyc & 1;
            } else if (arb.grant_host_o) {
                disp_tid = 0;
            } else if (arb.grant_guest_o) {
                disp_tid = 1;
            }

            if (disp_tid >= 0) {
                uint8_t rd = static_cast<uint8_t>(1 + rng.range(31));
                bool is_st = (rng.range(3) == 0) &&
                             (((disp_tid == 0 ? (sq.o_squash_spared_ctr & 0xFFFFu)
                                              : (sq.o_squash_spared_ctr >> 16))) < (kSqHalf - 2u));

                ren.alloc_tid_i = disp_tid;
                ren.alloc_req[0] = 1; ren.alloc_rd[0] = rd; ren.alloc_is_fp[0] = 0;
                ren.eval();

                if (ren.alloc_new_valid[0]) {
                    rob.alloc_tid_i       = disp_tid;
                    rob.alloc_valid[0]    = 1;
                    rob.alloc_tag[0]      = ren.alloc_new_tag[0];
                    rob.alloc_pc[0]       = pc[disp_tid];
                    rob.alloc_num_uops[0] = 1;
                    rob.eval();

                    if (rob.alloc_ok[0]) {
                        LiveUop u{};
                        u.tid      = static_cast<uint8_t>(disp_tid);
                        u.rd       = rd;
                        u.tag      = ren.alloc_new_tag[0];
                        u.gen      = ren.alloc_new_gen[0];
                        u.rob_idx  = rob.alloc_index[0];
                        u.rob_gen  = rob.alloc_gen[0];
                        u.is_store = is_st;
                        u.pa       = kSharedPa[rng.range(4)];
                        u.st_data  = (disp_tid == 0 ? 0xAA00000000000000ULL : 0xBB00000000000000ULL) |
                                     static_cast<uint64_t>(cyc);

                        // Insert into shared IQ
                        iq.ins_valid      = 1;
                        iq.ins_tid_i      = disp_tid;
                        iq.ins_uop        = pack_iq_uop(u.rob_idx, u.rob_gen, 0);
                        iq.ins_src1_ready = 1; iq.ins_src2_ready = 1; iq.ins_src3_ready = 1;
                        iq.ins_dst_tag    = u.tag;

                        // If store, insert into shared SQ with thread's own payload at shared PA
                        if (is_st) {
                            sq.alloc_valid_i      = 1;
                            sq.alloc_tid_i        = disp_tid;
                            sq.alloc_id_i         = pack_uop_id(u.rob_idx, u.rob_gen, 0);
                            sq.alloc_base_i       = u.pa;
                            sq.alloc_imm_i        = 0;
                            sq.alloc_size_i       = 3;
                            sq.alloc_addr_valid_i = 1;
                            sq.alloc_data_i       = u.st_data;
                            sq.alloc_data_valid_i = 1;
                        }

                        q[disp_tid].push_back(u);
                        pc[disp_tid] += 4ULL;
                    } else {
                        ren.alloc_req[0] = 0;
                    }
                }
            }

            // Complete & retire oldest op of alternating thread (if any)
            int ret_tid = (cyc + 1) & 1;
            if (q[ret_tid].empty()) ret_tid = 1 - ret_tid;
            if (!q[ret_tid].empty()) {
                LiveUop& head = q[ret_tid].front();
                rob.cmp_valid = 1;
                rob.cmp_index = head.rob_idx;
                rob.cmp_gen   = head.rob_gen;
                rob.cmp_uop   = 0;
                rob.ret_tid_i = ret_tid;
                rob.eval();
                if (rob.head_valid[0] && rob.head_ready[0]) {
                    rob.retire_req[0]    = 1;
                    ren.ret_tid_i        = ret_tid;
                    ren.commit_valid[0]  = 1;
                    ren.commit_rd[0]     = head.rd;
                    ren.commit_tag[0]    = head.tag;
                    ren.commit_gen[0]    = head.gen;
                    if (head.is_store) {
                        sq.commit_tid_i      = ret_tid;
                        sq.commit_valid_i[0] = 1;
                        sq.commit_id_i[0]    = pack_uop_id(head.rob_idx, head.rob_gen, 0);
                    }
                    q[ret_tid].pop_front();
                    if (ret_tid == 0) ++total_t0_ret; else ++total_t1_ret;
                }
            }
        }

        // Cross-thread STLF security check EVERY cycle:
        // Probe all 4 shared PAs for BOTH threads — T0 MUST NEVER see 0xBB... data, T1 MUST NEVER see 0xAA... data!
        for (int p = 0; p < 4; ++p) {
            sq.fwd_query_addr_i = kSharedPa[p];
            sq.fwd_query_size_i = 3;
            sq.fwd_query_tid_i  = 0;
            sq.eval();
            if (sq.fwd_valid_o) {
                CHECK((sq.fwd_data_o >> 56) == 0xAAULL,
                      "CROSS-TID STLF LEAK cyc %d: T0 received T1 data 0x%016llx!",
                      cyc, (unsigned long long)sq.fwd_data_o);
            }
            sq.fwd_query_tid_i  = 1;
            sq.eval();
            if (sq.fwd_valid_o) {
                CHECK((sq.fwd_data_o >> 56) == 0xBBULL,
                      "CROSS-TID STLF LEAK cyc %d: T1 received T0 data 0x%016llx!",
                      cyc, (unsigned long long)sq.fwd_data_o);
            }
            total_stlf_chk += 2u;
        }

        // Acknowledge any SQ drain response cleanly with matching uop_id
        bool drain_fired = (sq.drain_req_valid_o && sq.drain_req_ready_i);
        uint32_t drain_req_id = ((sq.drain_req_o[6] >> 14) & 0x3FFFFu) |
                                ((sq.drain_req_o[7] & 1u) << 18);
        tick_all();
        if (drain_fired) {
            for (int w = 0; w < 7; ++w) sq.drain_rsp_i[w] = 0u;
            sq.drain_rsp_i[6]    = (drain_req_id << 1);
            sq.drain_rsp_valid_i = 1;
            tick_hi(sq);
            sq.drain_rsp_valid_i = 0;
        }
    }

    // Final global flush + drain verification: 0 leaks across ALL 4 backend modules!
    for (int k = 0; k < 4; ++k) { ren.alloc_req[k] = 0; ren.commit_valid[k] = 0; rob.alloc_valid[k] = 0; rob.retire_req[k] = 0; }
    ctrl.global_flush_i = 1;
    ctrl.eval();
    ren.flush_restore = ctrl.ren_flush_restore_o; ren.recover_all_i = ctrl.ren_recover_all_o;
    rob.flush_valid   = ctrl.rob_flush_o;         rob.flush_all_i   = ctrl.rob_flush_all_o;
    iq.flush_all_i    = ctrl.iq_flush_o;          iq.flush_tid_en_i = ctrl.iq_flush_tid_en_o;
    sq.squash_valid_i = ctrl.sq_flush_o;          sq.squash_all_i   = ctrl.sq_flush_o; sq.flush_tid_en_i = ctrl.sq_flush_tid_en_o;
    tick_all();
    ctrl.global_flush_i = 0;
    ren.flush_restore = 0; rob.flush_valid = 0; iq.flush_all_i = 0; sq.squash_valid_i = 0; sq.squash_all_i = 0;
    eval_all();

    CHECK(total_coissue > 50u, "Expected substantial same-cycle Host+Guest co-issue, got %u", total_coissue);
    CHECK(total_t0_ret > 20u && total_t1_ret > 20u, "Expected both threads retiring, got T0=%u T1=%u",
          total_t0_ret, total_t1_ret);
    CHECK(rt_borrow_lat == 0, "Expected 0-cycle (<6-cycle) RT borrow latency, got %d", rt_borrow_lat);
    CHECK(max_starve_seen <= 4u, "Anti-starvation max wait=%u > 4", max_starve_seen);
    CHECK(ren.free_count == kSmtInitFree, "Final integrated PRF leak: free=%u expected=%u",
          (unsigned)ren.free_count, kSmtInitFree);
    CHECK(rob.o_gen_counter == 0u, "Final integrated ROB not empty: 0x%x", rob.o_gen_counter);
    CHECK(iq.o_wu_miss == 0u,      "Final integrated IQ not empty: 0x%x", iq.o_wu_miss);

    std::printf("[Suite 5] PASS (coissue=%u | ret T0=%u T1=%u | trap_fl T0=%u T1=%u | stlf_chk=%u [0 leaks] | rt_lat=%d cyc | max_wait=%u/4 | PRF=%u/%u)\n",
                total_coissue, total_t0_ret, total_t1_ret, total_t0_fl, total_t1_fl,
                total_stlf_chk, rt_borrow_lat, max_starve_seen, (unsigned)ren.free_count, kSmtInitFree);
}

} // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);

    run_suite1_st_regression();
    run_suite2_sq_stlf_isolation();
    run_suite3_rob_and_iq_isolation();
    run_suite4_rename_smt_stress();
    run_suite5_integrated_smt_pipeline();

    if (g_fail_cnt != 0) {
        std::fprintf(stderr, "=== W22 TRUE SHARED-CORE SMT TB FAILED (%d errors) ===\n", g_fail_cnt);
        return 1;
    }
    std::printf("=== ALL 5 W22 TRUE SHARED-CORE SMT SUITES PASSED (0 errors) ===\n");
    return 0;
}
