// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 v3.0 — Verilator Unit Testbench for `mosaic_chimera_l2_uoc.sv`
// (`sim/tb/w4_v31/tb_w4_v30_l2_uoc.cpp`)
// ============================================================================
// Verifies with a simulated 14-cycle latency DRAM backing store:
//   1. Boot-lock & auth gate refusal (`l2uoc_lock_i==0`, `l2uoc_en_i==0`,
//      `exec_perm_ok_i==0`) -> 0 DRAM transactions, 0 hits.
//   2. Victim spill -> L2 hit round-trip: 100% bit-exact 376b 4-uop payload +
//      105b HDR_EXT_W header + 3b cl_meta, SRC_L2UOC_HW==0xE, region bounds.
//   3. 1,000 / 1,000 random 1-bit DRAM tamper injections across all 1024 bits
//      of Line 0 + Line 1 -> mac_err_ctr == 1000, 0 false hits.
//   4. UOP_SYSTEM (cls==3'd5) spill ban & spill_has_trap_i rejection (0 DRAM
//      writes, o_sys_spill_drop_ctr_o increments) + invalid-lane cls==5 allowed.
//   5. 7+2 context isolation: ASID, VMID, PPN, pack_hash, decode_epoch,
//      ustate_entry, sp_entry, mode_key, guest_pc -> 0 cross-context hits.
//   6. O(1) hardware code_gen SMC invalidation (coh_inv, fence_i, inv_all),
//      in-flight SMC race during 14-cycle DRAM read, and 16-bit wrap
//      (0xFFFF -> 0x0000) automatic 128-bit key rotation invalidating stale
//      same-code_gen entries via MAC mismatch.
//   7. Bus read error (`mem_rsp_err_i == 1`) fail-closed miss fallback.
// ============================================================================

#include <array>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <random>
#include <unordered_map>

#include "Vmosaic_chimera_l2_uoc.h"
#include "verilated.h"

namespace {

constexpr uint32_t kSrcL2uocHw   = 0xE;
constexpr uint64_t kRegionBase   = 0x0000000080000000ULL;
constexpr uint64_t kRegionMask   = 0x000000000007FFFFULL; // 512 KiB = 4096 x 128B entries
constexpr uint32_t kDramLatency  = 14;
constexpr uint32_t kUopSystemCls = 5;

struct Line512 {
    std::array<uint32_t, 16> w{};
};

struct PendingRead {
    uint64_t ready_cycle;
    uint64_t addr;
    Line512  data;
    bool     err;
};

struct SpillEntry {
    uint64_t guest_pc;
    uint64_t phys_ppn;
    uint16_t asid;
    uint16_t vmid;
    uint32_t pack_hash;
    uint8_t  decode_epoch;
    uint8_t  ustate_entry;
    uint8_t  sp_entry;
    uint8_t  mode_key;
    std::array<uint32_t, 12> lanes{}; // 376b -> 12x32b (top word uses bits [23:0])
    std::array<uint32_t, 4>  hdr{};   // 105b -> 4x32b (top word uses bits [8:0])
    uint8_t  cl_meta;
    bool     has_trap;
};

class L2UocBench {
public:
    Vmosaic_chimera_l2_uoc dut;
    uint64_t cycle = 0;
    std::unordered_map<uint64_t, Line512> dram;
    std::deque<PendingRead> rd_pipe;
    uint64_t dram_writes = 0;
    uint64_t dram_reads  = 0;
    uint64_t last_wr_line0_addr = 0;
    uint64_t last_wr_line1_addr = 0;
    bool     inject_rd_err = false;
    bool     strict_gate_check = true;

    L2UocBench() {
        clear_inputs();
        dut.rst_n_i = 0;
        dut.clk_i   = 0;
        dut.eval();
    }

    void clear_inputs() {
        dut.l2uoc_en_i            = 0;
        dut.l2uoc_lock_i          = 0;
        dut.l2uoc_base_i          = kRegionBase;
        dut.l2uoc_size_mask_i     = kRegionMask;
        dut.exec_perm_ok_i        = 1;
        dut.trng_seed_i[0]        = 0x13579BDFU;
        dut.trng_seed_i[1]        = 0x2468ACE0U;
        dut.trng_seed_i[2]        = 0xDEADBEEFU;
        dut.trng_seed_i[3]        = 0xCAFEBABEU;
        dut.trng_seed_valid_i     = 0;
        dut.coh_inv_valid_i       = 0;
        dut.fence_i_i             = 0;
        dut.inv_all_i             = 0;
        dut.lk_req_valid_i        = 0;
        dut.lk_req_guest_pc_i     = 0;
        dut.lk_req_phys_ppn_i     = 0;
        dut.lk_req_asid_i         = 0;
        dut.lk_req_vmid_i         = 0;
        dut.lk_req_pack_hash_i    = 0;
        dut.lk_req_decode_epoch_i = 0;
        dut.lk_req_ustate_entry_i = 0;
        dut.lk_req_sp_entry_i     = 0;
        dut.lk_req_mode_key_i     = 0;
        dut.lk_rsp_ready_i        = 1;
        dut.spill_valid_i         = 0;
        dut.spill_guest_pc_i      = 0;
        dut.spill_phys_ppn_i      = 0;
        dut.spill_asid_i          = 0;
        dut.spill_vmid_i          = 0;
        dut.spill_pack_hash_i     = 0;
        dut.spill_decode_epoch_i  = 0;
        dut.spill_ustate_entry_i  = 0;
        dut.spill_sp_entry_i      = 0;
        dut.spill_mode_key_i      = 0;
        for (int i = 0; i < 12; ++i) dut.spill_lanes_i[i] = 0;
        for (int i = 0; i < 4; ++i)  dut.spill_hdr_i[i]   = 0;
        dut.spill_cl_meta_i       = 0;
        dut.spill_has_trap_i      = 0;
        dut.mem_req_ready_i       = 1;
        dut.mem_rsp_valid_i       = 0;
        for (int i = 0; i < 16; ++i) dut.mem_rsp_rdata_i[i] = 0;
        dut.mem_rsp_err_i         = 0;
    }

    void tick() {
        // Drive pending DRAM read response whose 14-cycle latency has elapsed
        if (!rd_pipe.empty() && rd_pipe.front().ready_cycle <= cycle) {
            dut.mem_rsp_valid_i = 1;
            for (int i = 0; i < 16; ++i) {
                dut.mem_rsp_rdata_i[i] = rd_pipe.front().data.w[i];
            }
            dut.mem_rsp_err_i = rd_pipe.front().err ? 1 : 0;
        } else {
            dut.mem_rsp_valid_i = 0;
            for (int i = 0; i < 16; ++i) dut.mem_rsp_rdata_i[i] = 0;
            dut.mem_rsp_err_i = 0;
        }

        dut.eval();

        // Check hardware-only SRC_ID and strict region bounds on every active bus request
        if (dut.rst_n_i && dut.mem_req_valid_o) {
            if (strict_gate_check && !(dut.l2uoc_en_i && dut.l2uoc_lock_i)) {
                std::fprintf(stderr, "FAIL: mem_req_valid_o asserted while !en || !lock\n");
                std::exit(1);
            }
            if (dut.mem_req_src_id_o != kSrcL2uocHw) {
                std::fprintf(stderr, "FAIL: mem_req_src_id_o=0x%x != 0x%x\n",
                             dut.mem_req_src_id_o, kSrcL2uocHw);
                std::exit(1);
            }
            const uint64_t addr = dut.mem_req_addr_o;
            if (addr < kRegionBase || addr > (kRegionBase + kRegionMask) || (addr & 63ULL) != 0) {
                std::fprintf(stderr, "FAIL: mem_req_addr_o=0x%llx outside locked region\n",
                             static_cast<unsigned long long>(addr));
                std::exit(1);
            }
        }

        // Capture bus handshakes at rising edge
        const bool req_fire = dut.rst_n_i && dut.mem_req_valid_o && dut.mem_req_ready_i;
        const bool rsp_fire = dut.rst_n_i && dut.mem_rsp_valid_i && dut.mem_rsp_ready_o;
        uint64_t req_addr = dut.mem_req_addr_o;
        bool     req_we   = dut.mem_req_we_o != 0;
        Line512  req_wdata{};
        if (req_fire && req_we) {
            for (int i = 0; i < 16; ++i) req_wdata.w[i] = dut.mem_req_wdata_o[i];
        }

        // Rising edge
        dut.clk_i = 1;
        dut.eval();

        if (req_fire) {
            if (req_we) {
                dram[req_addr] = req_wdata;
                dram_writes++;
                if ((req_addr & 64ULL) == 0) last_wr_line0_addr = req_addr;
                else                         last_wr_line1_addr = req_addr;
            } else {
                PendingRead pr{};
                pr.ready_cycle = cycle + kDramLatency;
                pr.addr        = req_addr;
                auto it        = dram.find(req_addr);
                if (it != dram.end()) pr.data = it->second;
                pr.err         = inject_rd_err;
                rd_pipe.push_back(pr);
                dram_reads++;
            }
        }
        if (rsp_fire) {
            rd_pipe.pop_front();
        }

        // Falling edge
        dut.clk_i = 0;
        dut.eval();
        cycle++;
    }

    void reset() {
        clear_inputs();
        dram.clear();
        rd_pipe.clear();
        dram_writes = 0;
        dram_reads  = 0;
        dut.rst_n_i = 0;
        for (int i = 0; i < 4; ++i) tick();
        dut.rst_n_i = 1;
        tick(); // Cycle 1 latches boot-ephemeral 128-bit key
    }

    void set_lane_cls(SpillEntry& e, int lane, uint32_t cls) {
        // cls[2:0] is at bit offset lane*94 + 72 inside spill_lanes_i
        const int bit_base = lane * 94 + 72;
        for (int b = 0; b < 3; ++b) {
            const int bit = bit_base + b;
            const int wi  = bit / 32;
            const int bi  = bit % 32;
            if ((cls >> b) & 1U) e.lanes[wi] |=  (1U << bi);
            else                 e.lanes[wi] &= ~(1U << bi);
        }
    }

    void set_hdr_uop_valid(SpillEntry& e, uint32_t vmask) {
        // uop_valid[3:0] is at bit offset 51..54 inside spill_hdr_i
        for (int b = 0; b < 4; ++b) {
            const int bit = 51 + b;
            const int wi  = bit / 32;
            const int bi  = bit % 32;
            if ((vmask >> b) & 1U) e.hdr[wi] |=  (1U << bi);
            else                   e.hdr[wi] &= ~(1U << bi);
        }
    }

    bool do_spill(const SpillEntry& e, bool expect_accept = true) {
        dut.spill_valid_i        = 1;
        dut.spill_guest_pc_i     = e.guest_pc;
        dut.spill_phys_ppn_i     = e.phys_ppn;
        dut.spill_asid_i         = e.asid;
        dut.spill_vmid_i         = e.vmid;
        dut.spill_pack_hash_i    = e.pack_hash;
        dut.spill_decode_epoch_i = e.decode_epoch;
        dut.spill_ustate_entry_i = e.ustate_entry;
        dut.spill_sp_entry_i     = e.sp_entry;
        dut.spill_mode_key_i     = e.mode_key;
        for (int i = 0; i < 12; ++i) dut.spill_lanes_i[i] = e.lanes[i];
        for (int i = 0; i < 4; ++i)  dut.spill_hdr_i[i]   = e.hdr[i];
        dut.spill_cl_meta_i      = e.cl_meta;
        dut.spill_has_trap_i     = e.has_trap ? 1 : 0;

        bool accepted = false;
        for (int t = 0; t < 40; ++t) {
            dut.eval();
            const bool ready = dut.spill_ready_o != 0;
            tick();
            if (ready) {
                accepted = true;
                break;
            }
        }
        dut.spill_valid_i = 0;
        if (!expect_accept) return accepted;
        if (!accepted) {
            std::fprintf(stderr, "FAIL: spill timed out waiting for spill_ready_o\n");
            std::exit(1);
        }
        // Wait until spill completes (FSM back to idle -> ready returns high when en&&lock)
        for (int t = 0; t < 40; ++t) {
            dut.eval();
            if (dut.spill_ready_o) break;
            tick();
        }
        return true;
    }

    struct LookupResult {
        bool accepted = false;
        bool got_rsp  = false;
        bool hit      = false;
        std::array<uint32_t, 12> lanes{};
        std::array<uint32_t, 4>  hdr{};
        uint8_t cl_meta = 0;
    };

    LookupResult do_lookup(const SpillEntry& e, bool expect_accept = true, int smc_at_cycle = -1) {
        LookupResult res{};
        dut.lk_req_valid_i        = 1;
        dut.lk_req_guest_pc_i     = e.guest_pc;
        dut.lk_req_phys_ppn_i     = e.phys_ppn;
        dut.lk_req_asid_i         = e.asid;
        dut.lk_req_vmid_i         = e.vmid;
        dut.lk_req_pack_hash_i    = e.pack_hash;
        dut.lk_req_decode_epoch_i = e.decode_epoch;
        dut.lk_req_ustate_entry_i = e.ustate_entry;
        dut.lk_req_sp_entry_i     = e.sp_entry;
        dut.lk_req_mode_key_i     = e.mode_key;

        for (int t = 0; t < 40; ++t) {
            dut.eval();
            const bool ready = dut.lk_req_ready_o != 0;
            tick();
            if (ready) {
                res.accepted = true;
                break;
            }
        }
        dut.lk_req_valid_i = 0;
        if (!expect_accept || !res.accepted) return res;

        for (int t = 0; t < 80; ++t) {
            dut.coh_inv_valid_i = (t == smc_at_cycle) ? 1 : 0;
            dut.eval();
            if (dut.lk_rsp_valid_o) {
                res.got_rsp = true;
                res.hit     = dut.lk_rsp_hit_o != 0;
                for (int i = 0; i < 12; ++i) res.lanes[i] = dut.lk_rsp_lanes_o[i];
                for (int i = 0; i < 4; ++i)  res.hdr[i]   = dut.lk_rsp_hdr_o[i];
                res.cl_meta = dut.lk_rsp_cl_meta_o;
                tick();
                dut.coh_inv_valid_i = 0;
                return res;
            }
            tick();
        }
        dut.coh_inv_valid_i = 0;
        std::fprintf(stderr, "FAIL: lookup timed out waiting for lk_rsp_valid_o\n");
        std::exit(1);
    }

    void pulse_smc(bool coh, bool fence_i, bool inv_all) {
        dut.coh_inv_valid_i = coh ? 1 : 0;
        dut.fence_i_i       = fence_i ? 1 : 0;
        dut.inv_all_i       = inv_all ? 1 : 0;
        tick();
        dut.coh_inv_valid_i = 0;
        dut.fence_i_i       = 0;
        dut.inv_all_i       = 0;
    }
};

SpillEntry make_sample_entry(uint64_t seed) {
    std::mt19937_64 rng(seed);
    SpillEntry e{};
    e.guest_pc     = 0x0000000040012340ULL ^ (rng() & 0xFFFF0ULL);
    e.phys_ppn     = rng() & ((1ULL << 44) - 1ULL);
    e.asid         = static_cast<uint16_t>(rng() & 0xFFFFU);
    e.vmid         = static_cast<uint16_t>(rng() & 0x3FFFU);
    e.pack_hash    = static_cast<uint32_t>(rng());
    e.decode_epoch = static_cast<uint8_t>(rng() & 0xFFU);
    e.ustate_entry = static_cast<uint8_t>(rng() & 0xFFU);
    e.sp_entry     = static_cast<uint8_t>(rng() & 0x1FU);
    e.mode_key     = static_cast<uint8_t>(rng() & 0xFFU);
    for (int i = 0; i < 12; ++i) e.lanes[i] = static_cast<uint32_t>(rng());
    e.lanes[11] &= 0x00FFFFFFU; // 376b = 11*32 + 24
    for (int i = 0; i < 4; ++i) e.hdr[i] = static_cast<uint32_t>(rng());
    e.hdr[3] &= 0x000001FFU;    // 105b = 3*32 + 9
    e.cl_meta  = static_cast<uint8_t>(rng() & 0x7U);
    e.has_trap = false;
    // Ensure valid lanes do not accidentally encode UOP_SYSTEM (3'd5)
    for (int lane = 0; lane < 4; ++lane) {
        const int bit_base = lane * 94 + 72;
        uint32_t cls = 0;
        for (int b = 0; b < 3; ++b) {
            const int bit = bit_base + b;
            cls |= (((e.lanes[bit / 32] >> (bit % 32)) & 1U) << b);
        }
        if (cls == kUopSystemCls) {
            // Change to UOP_ALU (0)
            for (int b = 0; b < 3; ++b) {
                const int bit = bit_base + b;
                e.lanes[bit / 32] &= ~(1U << (bit % 32));
            }
        }
    }
    return e;
}

} // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    L2UocBench tb;
    tb.reset();

    // =========================================================================
    // Test 1: Layer 1 Boot-Lock & ExecPerm Refusal (0 DRAM traffic, 0 hits)
    // =========================================================================
    SpillEntry e0 = make_sample_entry(0xA1B2C3D4ULL);
    tb.set_hdr_uop_valid(e0, 0xF);

    // 1a: en=1, lock=0 -> refused!
    tb.dut.l2uoc_en_i     = 1;
    tb.dut.l2uoc_lock_i   = 0;
    tb.dut.exec_perm_ok_i = 1;
    assert(!tb.do_spill(e0, /*expect_accept=*/false));
    auto r_unlocked = tb.do_lookup(e0, /*expect_accept=*/false);
    assert(!r_unlocked.accepted && !r_unlocked.hit);
    assert(tb.dram_writes == 0 && tb.dram_reads == 0);

    // 1b: en=0, lock=1 -> refused!
    tb.dut.l2uoc_en_i   = 0;
    tb.dut.l2uoc_lock_i = 1;
    assert(!tb.do_spill(e0, /*expect_accept=*/false));
    assert(tb.dram_writes == 0 && tb.dram_reads == 0);

    // 1c: en=1, lock=1, exec_perm_ok=0 -> lookup refused!
    tb.dut.l2uoc_en_i     = 1;
    tb.dut.l2uoc_lock_i   = 1;
    tb.dut.exec_perm_ok_i = 0;
    auto r_nx = tb.do_lookup(e0, /*expect_accept=*/false);
    assert(!r_nx.accepted && !r_nx.hit && tb.dram_reads == 0);
    tb.dut.exec_perm_ok_i = 1;
    std::printf("[PASS] Test 1: Layer 1 boot-lock & exec_perm refusal (0 DRAM ops)\n");

    // =========================================================================
    // Test 2: Cold Miss on Empty DRAM + Spill -> L2 Hit Round-Trip (Bit-Exact!)
    // =========================================================================
    auto r_cold = tb.do_lookup(e0);
    assert(r_cold.got_rsp && !r_cold.hit);
    assert(tb.dut.o_mac_err_ctr_o == 0); // Empty DRAM cold miss must NOT count as MAC error
    assert(tb.dut.o_lk_miss_ctr_o == 1);

    assert(tb.do_spill(e0));
    assert(tb.dut.o_spill_wr_ctr_o == 1);
    assert(tb.dram_writes == 2); // Beat 0 (Line 0) + Beat 1 (Line 1)
    const uint64_t l0_addr = tb.last_wr_line0_addr;
    const uint64_t l1_addr = tb.last_wr_line1_addr;
    assert((l0_addr | 64ULL) == l1_addr);

    auto r_hit = tb.do_lookup(e0);
    assert(r_hit.got_rsp && r_hit.hit);
    assert(r_hit.lanes == e0.lanes);
    assert(r_hit.hdr == e0.hdr);
    assert(r_hit.cl_meta == e0.cl_meta);
    assert(tb.dut.o_lk_hit_ctr_o == 1);
    assert(tb.dut.o_mac_err_ctr_o == 0);
    std::printf("[PASS] Test 2: Spill -> 14-cycle DRAM -> L2 hit 100%% bit-exact (376b lanes + 105b hdr + 3b meta)\n");

    // =========================================================================
    // Test 3: 1,000 / 1,000 Random 1-Bit DRAM Tamper Injections Caught!
    // =========================================================================
    std::mt19937 rng_tamper(20261219U);
    uint32_t tamper_caught = 0;
    uint32_t false_hits    = 0;
    const Line512 orig_l0  = tb.dram.at(l0_addr);
    const Line512 orig_l1  = tb.dram.at(l1_addr);
    for (int i = 0; i < 1000; ++i) {
        // Pick random bit across ALL 1024 bits of Line 0 + Line 1 (incl. payload, hdr, tag, valid, MAC!)
        const uint32_t bit = rng_tamper() % 1024U;
        tb.dram[l0_addr] = orig_l0;
        tb.dram[l1_addr] = orig_l1;
        if (bit < 512U) {
            tb.dram[l0_addr].w[bit / 32U] ^= (1U << (bit % 32U));
        } else {
            const uint32_t b1 = bit - 512U;
            tb.dram[l1_addr].w[b1 / 32U] ^= (1U << (b1 % 32U));
        }
        const uint32_t before_err = tb.dut.o_mac_err_ctr_o;
        auto r_tamp = tb.do_lookup(e0);
        assert(r_tamp.got_rsp);
        if (r_tamp.hit) {
            false_hits++;
        }
        if (tb.dut.o_mac_err_ctr_o == before_err + 1) {
            tamper_caught++;
        }
    }
    // Restore clean DRAM and verify hit returns cleanly
    tb.dram[l0_addr] = orig_l0;
    tb.dram[l1_addr] = orig_l1;
    assert(false_hits == 0);
    assert(tamper_caught == 1000);
    assert(tb.dut.o_mac_err_ctr_o == 1000);
    auto r_restored = tb.do_lookup(e0);
    assert(r_restored.got_rsp && r_restored.hit && r_restored.lanes == e0.lanes);
    std::printf("[PASS] Test 3: 1000/1000 random 1-bit DRAM tampers caught (mac_err_ctr=%u, false_hits=%u)\n",
                tb.dut.o_mac_err_ctr_o, false_hits);

    // =========================================================================
    // Test 4: UOP_SYSTEM Spill Ban & Trap Spill Ban
    // =========================================================================
    const uint64_t wr_before_sys = tb.dram_writes;
    for (int lane = 0; lane < 4; ++lane) {
        SpillEntry es = make_sample_entry(0x5500ULL + lane);
        tb.set_hdr_uop_valid(es, 1U << lane);
        tb.set_lane_cls(es, lane, kUopSystemCls);
        assert(tb.do_spill(es));
    }
    SpillEntry etrap = make_sample_entry(0x5599ULL);
    tb.set_hdr_uop_valid(etrap, 0x3);
    etrap.has_trap = true;
    assert(tb.do_spill(etrap));
    assert(tb.dram_writes == wr_before_sys); // ZERO DRAM writes!
    assert(tb.dut.o_sys_spill_drop_ctr_o == 5);

    // Invalid lane with cls==5 must NOT trigger false drop!
    SpillEntry einv = make_sample_entry(0x55AAULL);
    tb.set_hdr_uop_valid(einv, 0x1); // Only lane 0 valid
    tb.set_lane_cls(einv, 3, kUopSystemCls); // Lane 3 invalid
    assert(tb.do_spill(einv));
    assert(tb.dram_writes == wr_before_sys + 2);
    assert(tb.dut.o_sys_spill_drop_ctr_o == 5);
    std::printf("[PASS] Test 4: UOP_SYSTEM (cls==5) & trap spill ban verified (drops=%u, 0 DRAM writes)\n",
                tb.dut.o_sys_spill_drop_ctr_o);

    // =========================================================================
    // Test 5: 7+2 Field Context Isolation (0 Cross-Context False Hits)
    // =========================================================================
    // Re-spill e0 cleanly to ensure its slot is live
    assert(tb.do_spill(e0));
    auto check_ctx_miss = [&](const char* name, SpillEntry mod) {
        auto r = tb.do_lookup(mod);
        if (!r.got_rsp || r.hit) {
            std::fprintf(stderr, "FAIL: cross-%s isolation breach!\n", name);
            std::exit(1);
        }
    };
    { SpillEntry m = e0; m.guest_pc     ^= 4ULL;   check_ctx_miss("guest_pc", m); }
    { SpillEntry m = e0; m.phys_ppn     ^= 1ULL;   check_ctx_miss("phys_ppn", m); }
    { SpillEntry m = e0; m.asid         ^= 1U;     check_ctx_miss("asid", m); }
    { SpillEntry m = e0; m.vmid         ^= 1U;     check_ctx_miss("vmid", m); }
    { SpillEntry m = e0; m.pack_hash    ^= 1U;     check_ctx_miss("pack_hash", m); }
    { SpillEntry m = e0; m.decode_epoch ^= 1U;     check_ctx_miss("decode_epoch", m); }
    { SpillEntry m = e0; m.ustate_entry ^= 1U;     check_ctx_miss("ustate_entry", m); }
    { SpillEntry m = e0; m.sp_entry     ^= 1U;     check_ctx_miss("sp_entry", m); }
    { SpillEntry m = e0; m.mode_key     ^= 1U;     check_ctx_miss("mode_key", m); }
    // Original e0 still hits!
    auto r_orig = tb.do_lookup(e0);
    assert(r_orig.got_rsp && r_orig.hit);
    std::printf("[PASS] Test 5: 7+2 context isolation (PC/PPN/ASID/VMID/pack/epoch/ustate/sp/mode) 0 false hits\n");

    // =========================================================================
    // Test 6: O(1) code_gen SMC Invalidation + In-Flight SMC Race + 16b Key Wrap
    // =========================================================================
    // 6a: In-flight SMC race (SMC fires at cycle 6 of the 14-cycle DRAM read!)
    const uint16_t cg0 = tb.dut.code_gen_o;
    auto r_race = tb.do_lookup(e0, /*expect_accept=*/true, /*smc_at_cycle=*/6);
    assert(r_race.got_rsp && !r_race.hit);
    assert(tb.dut.code_gen_o == static_cast<uint16_t>(cg0 + 1));

    // 6b: Subsequent lookup after SMC misses cleanly without MAC error
    const uint32_t mac_err_before_smc = tb.dut.o_mac_err_ctr_o;
    auto r_post_smc = tb.do_lookup(e0);
    assert(r_post_smc.got_rsp && !r_post_smc.hit);
    assert(tb.dut.o_mac_err_ctr_o == mac_err_before_smc); // Stale code_gen is clean miss, not tamper

    // 6c: fence_i_i and inv_all_i also increment code_gen_o in 1 cycle
    tb.pulse_smc(false, true, false);
    assert(tb.dut.code_gen_o == static_cast<uint16_t>(cg0 + 2));
    tb.pulse_smc(false, false, true);
    assert(tb.dut.code_gen_o == static_cast<uint16_t>(cg0 + 3));

    // 6d: 16-bit rollover (wrap 0xFFFF -> 0x0000) rotates 128-bit secret key!
    // Spill e_wrap at current code_gen, then advance exactly 65536 SMCs back to SAME code_gen!
    SpillEntry e_wrap = make_sample_entry(0x77778888ULL);
    tb.set_hdr_uop_valid(e_wrap, 0xF);
    const uint16_t cg_wrap = tb.dut.code_gen_o;
    assert(tb.do_spill(e_wrap));
    const uint64_t wrap_l0 = tb.last_wr_line0_addr;
    const uint64_t wrap_l1 = tb.last_wr_line1_addr;
    auto r_pre_wrap = tb.do_lookup(e_wrap);
    assert(r_pre_wrap.got_rsp && r_pre_wrap.hit);

    // Pulse coh_inv_valid_i 65536 times so code_gen_o wraps through 0xFFFF -> 0x0000 -> cg_wrap
    const uint32_t rot_before = tb.dut.o_key_rot_ctr_o;
    tb.dut.coh_inv_valid_i = 1;
    for (int i = 0; i < 65536; ++i) tb.tick();
    tb.dut.coh_inv_valid_i = 0;
    assert(tb.dut.code_gen_o == cg_wrap);
    assert(tb.dut.o_key_rot_ctr_o == rot_before + 1);

    // Even if an attacker copies the old pre-wrap lines into the new hashed index,
    // MAC fails because the 128-bit secret key rotated!
    // First probe at natural new index (should miss), then also test replay attack at new index!
    auto r_post_wrap = tb.do_lookup(e_wrap);
    assert(r_post_wrap.got_rsp && !r_post_wrap.hit);

    // Spill fresh entry under rotated key -> must hit cleanly!
    assert(tb.do_spill(e_wrap));
    const uint64_t new_l0 = tb.last_wr_line0_addr;
    const uint64_t new_l1 = tb.last_wr_line1_addr;
    auto r_fresh = tb.do_lookup(e_wrap);
    assert(r_fresh.got_rsp && r_fresh.hit && r_fresh.lanes == e_wrap.lanes);

    // Replay attack: overwrite new slot with old pre-wrap (same code_gen!) ciphertext+MAC!
    tb.dram[new_l0] = tb.dram.at(wrap_l0);
    tb.dram[new_l1] = tb.dram.at(wrap_l1);
    const uint32_t mac_err_before_replay = tb.dut.o_mac_err_ctr_o;
    auto r_replay = tb.do_lookup(e_wrap);
    assert(r_replay.got_rsp && !r_replay.hit);
    assert(tb.dut.o_mac_err_ctr_o == mac_err_before_replay + 1);
    std::printf("[PASS] Test 6: O(1) SMC + in-flight SMC race + 65536-wrap key rotation replay defense (rot=%u)\n",
                tb.dut.o_key_rot_ctr_o);

    // =========================================================================
    // Test 7: Bus Read Error (`mem_rsp_err_i == 1`) Fail-Closed Fallback
    // =========================================================================
    assert(tb.do_spill(e_wrap));
    tb.inject_rd_err = true;
    auto r_err = tb.do_lookup(e_wrap);
    tb.inject_rd_err = false;
    assert(r_err.got_rsp && !r_err.hit);
    std::printf("[PASS] Test 7: DRAM bus error fail-closed fallback\n");

    std::printf("ALL 7/7 W4 v3.0 L2-UOC VERILATOR TESTS PASSED! (hits=%u, misses=%u, spills=%u, mac_err=%u, sys_drops=%u, smc=%u, key_rot=%u)\n",
                tb.dut.o_lk_hit_ctr_o, tb.dut.o_lk_miss_ctr_o, tb.dut.o_spill_wr_ctr_o,
                tb.dut.o_mac_err_ctr_o, tb.dut.o_sys_spill_drop_ctr_o,
                tb.dut.o_smc_inv_ctr_o, tb.dut.o_key_rot_ctr_o);
    return 0;
}
