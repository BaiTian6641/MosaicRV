// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_l2_moxor_cluster.cpp -- Directed Verilator Verification Suite for:
//   1. Parameterized Banked MoXOR-L2 + PRCT/SLO Directory across 1, 2, 4, 6
//      (3-Pod non-pow2), and 8 masters (decoupled from 2/4/8 XOR banks),
//      full TileLink 1.8.1 TL-C coherence, Far Atomics (RV64A/Zabha/Zacas),
//      Ztso snoop hold-off, and 1-cycle page_epoch / UOC / Preview-Hint hooks.
//   2. 16B-Quantum Zero-Adder MoXOR Compression (ZERO_0B, STAR_XOR_16B,
//      4:1 Sv48/16KB PTE TPL_XOR_16B, STAR_XOR_32B, TPL_XOR_32B Sparse-3W,
//      RAW_64B), OPT_LOCAL_TPL_LINK beat folding, and MoXOR-RAS live MBIST
//      256-bit MBU 0-cycle self-healing + clean RAW_64B DBE miss-refetch.
//   3. Pod-Elastic Local Home-Bank Fast-Lane (3c Fused hit) & 1-cycle rebind.
//   4. Configurable 4-Tier Cluster Cross-Verification (CLUSTER_TMR 2-of-3
//      voter with temporal skew D={0,2,4}, PEER_CROSS_AUDIT MISR-64 dynamic
//      faulty-core fencing on 6-core cluster, POD_DCLS) + Coh-Sentinel live
//      dual-rail bus clamp capture.
// ============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <array>
#include <unordered_map>
#include <vector>

#include "verilated.h"
#include "Vmoxor_l2_1m.h"
#include "Vmoxor_l2_2m.h"
#include "Vmoxor_l2_4m.h"
#include "Vmoxor_l2_6m.h"
#include "Vmoxor_l2_8m.h"
#include "Vmoxor_bank.h"
#include "Vmoxor_xver.h"
#include "Vmoxor_sentinel.h"

static int g_pass = 0;
static int g_fail = 0;

double sc_time_stamp() { return 0.0; }

#define CHECK(cond, msg, ...) do {                                            \
    if (cond) {                                                               \
        g_pass++;                                                             \
    } else {                                                                  \
        g_fail++;                                                             \
        std::fprintf(stderr, "[FAIL] " msg "\n", ##__VA_ARGS__);              \
    }                                                                         \
} while (0)

static inline void set_w512(uint32_t* dst, const uint64_t words[8]) {
    for (int i = 0; i < 8; ++i) {
        dst[i * 2 + 0] = static_cast<uint32_t>(words[i] & 0xFFFFFFFFULL);
        dst[i * 2 + 1] = static_cast<uint32_t>(words[i] >> 32);
    }
}

static inline void get_w512(const uint32_t* src, uint64_t words[8]) {
    for (int i = 0; i < 8; ++i) {
        words[i] = static_cast<uint64_t>(src[i * 2 + 0]) |
                   (static_cast<uint64_t>(src[i * 2 + 1]) << 32);
    }
}

// Generic helper to read/write bit slices in Verilator VlWide or scalar ports
template <typename T>
static inline void clear_wide(T& v) {
    std::memset(&v, 0, sizeof(v));
}

static inline void write_bits_u64(uint32_t* words, int bit_off, int width, uint64_t val) {
    for (int b = 0; b < width; ++b) {
        int pos = bit_off + b;
        uint32_t mask = 1U << (pos & 31);
        if ((val >> b) & 1ULL) words[pos >> 5] |= mask;
        else                   words[pos >> 5] &= ~mask;
    }
}

static inline uint64_t read_bits_u64(const uint32_t* words, int bit_off, int width) {
    uint64_t out = 0;
    for (int b = 0; b < width; ++b) {
        int pos = bit_off + b;
        if ((words[pos >> 5] >> (pos & 31)) & 1U) out |= (1ULL << b);
    }
    return out;
}

template <typename T>
static inline void set_field(T& port, int bit_off, int width, uint64_t val) {
    if constexpr (std::is_integral_v<T>) {
        uint64_t mask = (width == 64) ? ~0ULL : ((1ULL << width) - 1ULL);
        uint64_t cur  = static_cast<uint64_t>(port);
        cur &= ~(mask << bit_off);
        cur |= (val & mask) << bit_off;
        port = static_cast<T>(cur);
    } else {
        write_bits_u64(reinterpret_cast<uint32_t*>(&port), bit_off, width, val);
    }
}

template <typename T>
static inline uint64_t get_field(const T& port, int bit_off, int width) {
    if constexpr (std::is_integral_v<T>) {
        uint64_t mask = (width == 64) ? ~0ULL : ((1ULL << width) - 1ULL);
        return (static_cast<uint64_t>(port) >> bit_off) & mask;
    } else {
        return read_bits_u64(reinterpret_cast<const uint32_t*>(&port), bit_off, width);
    }
}

// Simple 64B-line backing memory model for AXI4 CWF WRAP reads & INCR writes
struct AxiBackingMem {
    std::unordered_map<uint64_t, std::array<uint64_t, 8>> lines;

    void set_line(uint64_t line_pa, const uint64_t w[8]) {
        uint64_t key = line_pa & ~63ULL;
        std::array<uint64_t, 8> arr;
        for (int i = 0; i < 8; ++i) arr[i] = w[i];
        lines[key] = arr;
    }

    uint64_t get_word(uint64_t pa) const {
        uint64_t key = pa & ~63ULL;
        auto it = lines.find(key);
        if (it == lines.end()) return 0xDEADBEEF00000000ULL | (pa & 0xFFFFULL);
        return it->second[(pa >> 3) & 7];
    }

    void set_word(uint64_t pa, uint64_t val) {
        uint64_t key = pa & ~63ULL;
        if (lines.find(key) == lines.end()) {
            lines[key] = {0, 0, 0, 0, 0, 0, 0, 0};
        }
        lines[key][(pa >> 3) & 7] = val;
    }
};

// ============================================================================
// Suite 1: Parameterized Multi-Master / Multi-Bank Coherence Harness
// Instantiated cleanly for (1M/2B), (2M/2B), (4M/4B), (6M/4B), and (8M/8B)!
// ============================================================================
template <typename DUT, int M, int B>
static void run_cluster_coherence_suite(const char* label) {
    std::printf("--- Suite 1 [%s]: NUM_MASTERS=%d, NUM_BANKS=%d ---\n", label, M, B);
    DUT dut;
    AxiBackingMem mem;

    auto tick = [&]() {
        dut.clk_i = 0;
        dut.eval();
        dut.clk_i = 1;
        dut.eval();
    };

    // Reset & default ties
    dut.rst_i = 1;
    dut.test_en_i = 0;
    dut.ras_mode_i = 0;
    dut.strict_dom_iso_i = 1;
    dut.const_lat_en_i = 1;
    dut.opt_local_tpl_en_i = 1;
    dut.pod_fused_en_i = 0;
    dut.pod_home_master_i = 0;
    dut.pod_mode_rebind_i = 0;
    dut.pod_rebind_owner_i = 0;
    dut.tpl64_wr_valid_i = 0;
    dut.tpl64_wr_dom_i = 0;
    dut.tpl64_wr_idx_i = 0;
    dut.tpl64_wr_data_i = 0;
    dut.tpl512_wr_valid_i = 0;
    dut.tpl512_wr_dom_i = 0;
    dut.tpl512_wr_idx_i = 0;
    clear_wide(dut.tpl512_wr_data_i);
    dut.dom_flush_valid_i = 0;
    dut.dom_flush_id_i = 0;
    dut.barrier_req_valid_i = 0;
    dut.barrier_req_kind_i = 0;
    dut.barrier_req_ppn_i = 0;
    dut.barrier_req_pg16k_i = 0;
    dut.barrier_req_exec_i = 0;
    dut.ztso_snoop_busy_i = 0;

    dut.tl_a_valid_i = 0;
    clear_wide(dut.tl_a_opcode_i);
    clear_wide(dut.tl_a_param_i);
    clear_wide(dut.tl_a_size_i);
    clear_wide(dut.tl_a_source_i);
    clear_wide(dut.tl_a_addr_i);
    clear_wide(dut.tl_a_mask_i);
    clear_wide(dut.tl_a_data_i);
    clear_wide(dut.tl_a_dom_i);
    dut.tl_a_pg16k_i = 0;
    dut.tl_a_cas_i = 0;
    clear_wide(dut.tl_a_cas_cmp_i);

    dut.tl_b_ready_i = (1U << M) - 1U;
    dut.tl_c_valid_i = 0;
    clear_wide(dut.tl_c_opcode_i);
    clear_wide(dut.tl_c_param_i);
    clear_wide(dut.tl_c_size_i);
    clear_wide(dut.tl_c_source_i);
    clear_wide(dut.tl_c_addr_i);
    clear_wide(dut.tl_c_line_i);
    clear_wide(dut.tl_c_dom_i);

    dut.tl_d_ready_i = (1U << M) - 1U;
    dut.tl_e_valid_i = 0;
    clear_wide(dut.tl_e_sink_i);

    dut.axi_arready_i = (1U << B) - 1U;
    dut.axi_rvalid_i = 0;
    clear_wide(dut.axi_rdata_i);
    clear_wide(dut.axi_rresp_i);
    dut.axi_rlast_i = 0;
    dut.axi_awready_i = (1U << B) - 1U;
    dut.axi_wready_i = (1U << B) - 1U;
    dut.axi_bvalid_i = 0;
    clear_wide(dut.axi_bresp_i);

    for (int i = 0; i < 4; ++i) tick();
    dut.rst_i = 0;
    tick();

    // Per-bank AXI4 responder + per-master L1 dirty shadow for ProbeAckData
    struct BankAxi {
        bool     r_active = false;
        uint64_t r_base   = 0;
        int      r_beat   = 0;
        bool     w_active = false;
        uint64_t w_base   = 0;
        int      w_beat   = 0;
        bool     b_pend   = false;
    };
    std::array<BankAxi, B> b_axi;

    struct MasterCache {
        bool                  dirty = false;
        uint64_t              addr  = 0;
        std::array<uint64_t, 8> line{};
        bool                  c_pend = false;
        uint64_t              c_addr = 0;
        uint8_t               c_op   = 4;
        uint8_t               c_src  = 0;
        bool                  e_pend = false;
        uint8_t               e_sink = 0;
    };
    std::array<MasterCache, M> mc;

    int probe_count = 0;
    int dirty_probeack_count = 0;
    int axi_wb_count = 0;

    auto step_env = [&]() {
        // Drive AXI4 R / B responses and TileLink C / E responses cleanly
        uint32_t rval_mask = 0;
        uint32_t rlast_mask = 0;
        uint32_t bval_mask = 0;
        clear_wide(dut.axi_rdata_i);

        for (int b = 0; b < B; ++b) {
            if (b_axi[b].r_active) {
                rval_mask |= (1U << b);
                int widx = ((b_axi[b].r_base >> 3) + b_axi[b].r_beat) & 7;
                uint64_t word = mem.get_word((b_axi[b].r_base & ~63ULL) + (widx * 8));
                set_field(dut.axi_rdata_i, b * 64, 64, word);
                if (b_axi[b].r_beat == 7) rlast_mask |= (1U << b);
            }
            if (b_axi[b].b_pend) {
                bval_mask |= (1U << b);
            }
        }
        dut.axi_rvalid_i = rval_mask;
        dut.axi_rlast_i  = rlast_mask;
        dut.axi_bvalid_i = bval_mask;

        uint32_t c_val = 0;
        uint32_t e_val = 0;
        for (int m = 0; m < M; ++m) {
            if (mc[m].c_pend) {
                c_val |= (1U << m);
                set_field(dut.tl_c_opcode_i, m * 3, 3, mc[m].c_op);
                set_field(dut.tl_c_param_i,  m * 3, 3, 0);
                set_field(dut.tl_c_size_i,   m * 3, 3, 6);
                set_field(dut.tl_c_source_i, m * 4, 4, mc[m].c_src);
                set_field(dut.tl_c_addr_i,   m * 48, 48, mc[m].c_addr);
                set_field(dut.tl_c_dom_i,    m * 2, 2, 0);
                for (int w = 0; w < 8; ++w) {
                    set_field(dut.tl_c_line_i, m * 512 + w * 64, 64, mc[m].line[w]);
                }
            }
            if (mc[m].e_pend) {
                e_val |= (1U << m);
                set_field(dut.tl_e_sink_i, m * 4, 4, mc[m].e_sink);
            }
        }
        dut.tl_c_valid_i = c_val;
        dut.tl_e_valid_i = e_val;

        dut.clk_i = 0;
        dut.eval();

        // Capture handshakes before rising edge
        std::array<bool, B> ar_fire{}, r_fire{}, aw_fire{}, w_fire{}, b_fire{};
        std::array<uint64_t, B> ar_addr{}, aw_addr{}, w_data{};
        std::array<bool, M> b_probe_fire{}, c_fire{}, e_fire{};
        std::array<uint64_t, M> b_addr{};
        std::array<uint8_t, M> b_src{};

        for (int b = 0; b < B; ++b) {
            ar_fire[b] = ((dut.axi_arvalid_o >> b) & 1U) && ((dut.axi_arready_i >> b) & 1U);
            ar_addr[b] = get_field(dut.axi_araddr_o, b * 48, 48);
            r_fire[b]  = ((dut.axi_rvalid_i >> b) & 1U) && ((dut.axi_rready_o >> b) & 1U);
            aw_fire[b] = ((dut.axi_awvalid_o >> b) & 1U) && ((dut.axi_awready_i >> b) & 1U);
            aw_addr[b] = get_field(dut.axi_awaddr_o, b * 48, 48);
            w_fire[b]  = ((dut.axi_wvalid_o >> b) & 1U) && ((dut.axi_wready_i >> b) & 1U);
            w_data[b]  = get_field(dut.axi_wdata_o, b * 64, 64);
            b_fire[b]  = ((dut.axi_bvalid_i >> b) & 1U) && ((dut.axi_bready_o >> b) & 1U);
        }
        for (int m = 0; m < M; ++m) {
            b_probe_fire[m] = ((dut.tl_b_valid_o >> m) & 1U) && ((dut.tl_b_ready_i >> m) & 1U);
            b_addr[m]       = get_field(dut.tl_b_addr_o, m * 48, 48);
            b_src[m]        = static_cast<uint8_t>(get_field(dut.tl_b_source_o, m * 4, 4));
            c_fire[m]       = ((dut.tl_c_valid_i >> m) & 1U) && ((dut.tl_c_ready_o >> m) & 1U);
            e_fire[m]       = ((dut.tl_e_valid_i >> m) & 1U) && ((dut.tl_e_ready_o >> m) & 1U);
        }

        dut.clk_i = 1;
        dut.eval();

        // Advance env models
        for (int b = 0; b < B; ++b) {
            if (ar_fire[b]) {
                b_axi[b].r_active = true;
                b_axi[b].r_base   = ar_addr[b];
                b_axi[b].r_beat   = 0;
            } else if (r_fire[b]) {
                if (b_axi[b].r_beat == 7) b_axi[b].r_active = false;
                else b_axi[b].r_beat++;
            }
            if (aw_fire[b]) {
                b_axi[b].w_active = true;
                b_axi[b].w_base   = aw_addr[b];
                b_axi[b].w_beat   = 0;
            }
            if (w_fire[b] && b_axi[b].w_active) {
                mem.set_word((b_axi[b].w_base & ~63ULL) + (b_axi[b].w_beat * 8), w_data[b]);
                if (b_axi[b].w_beat == 7) {
                    b_axi[b].w_active = false;
                    b_axi[b].b_pend   = true;
                    axi_wb_count++;
                } else {
                    b_axi[b].w_beat++;
                }
            }
            if (b_fire[b]) {
                b_axi[b].b_pend = false;
            }
        }
        for (int m = 0; m < M; ++m) {
            if (c_fire[m]) {
                mc[m].c_pend = false;
                if (mc[m].c_op == 5) {
                    mc[m].dirty = false;
                    dirty_probeack_count++;
                }
            }
            if (e_fire[m]) {
                mc[m].e_pend = false;
            }
            if (b_probe_fire[m]) {
                probe_count++;
                mc[m].c_pend = true;
                mc[m].c_addr = b_addr[m];
                mc[m].c_src  = b_src[m];
                if (mc[m].dirty && ((mc[m].addr & ~63ULL) == (b_addr[m] & ~63ULL))) {
                    mc[m].c_op = 5; // ProbeAckData!
                } else {
                    mc[m].c_op = 4; // ProbeAck
                }
            }
        }
    };

    // Helper: issue a TileLink A transaction from master `m` and await D (+ E for Grant)
    auto do_tl_a = [&](int m, uint8_t opcode, uint8_t param, uint64_t addr,
                       uint64_t wdata, bool is_cas, uint64_t cas_cmp,
                       uint64_t& rdata_out, uint64_t line_out[8], uint8_t& d_param_out,
                       uint8_t& beats_out) -> int {
        int cyc = 0;
        bool a_sent = false;
        bool d_got  = false;
        while (cyc < 200) {
            if (!a_sent) {
                dut.tl_a_valid_i = (1U << m);
                set_field(dut.tl_a_opcode_i, m * 3, 3, opcode);
                set_field(dut.tl_a_param_i,  m * 3, 3, param);
                set_field(dut.tl_a_size_i,   m * 3, 3, (opcode == 6 || opcode == 7) ? 6 : 3);
                set_field(dut.tl_a_source_i, m * 4, 4, (m & 0xF));
                set_field(dut.tl_a_addr_i,   m * 48, 48, addr);
                set_field(dut.tl_a_mask_i,   m * 8, 8, 0xFF);
                set_field(dut.tl_a_data_i,   m * 64, 64, wdata);
                set_field(dut.tl_a_dom_i,    m * 2, 2, 0);
                dut.tl_a_pg16k_i = 0;
                dut.tl_a_cas_i   = is_cas ? (1U << m) : 0;
                set_field(dut.tl_a_cas_cmp_i, m * 64, 64, cas_cmp);
            } else {
                dut.tl_a_valid_i = 0;
                dut.tl_a_cas_i   = 0;
            }

            dut.clk_i = 0;
            dut.eval();
            bool a_fire = !a_sent && ((dut.tl_a_ready_o >> m) & 1U);
            bool d_fire = a_sent && !d_got && ((dut.tl_d_valid_o >> m) & 1U);
            uint8_t d_op = 0;
            uint8_t d_sink = 0;
            if (d_fire) {
                d_op        = static_cast<uint8_t>(get_field(dut.tl_d_opcode_o, m * 3, 3));
                d_param_out = static_cast<uint8_t>(get_field(dut.tl_d_param_o,  m * 2, 2));
                d_sink      = static_cast<uint8_t>(get_field(dut.tl_d_sink_o,   m * 4, 4));
                beats_out   = static_cast<uint8_t>(get_field(dut.tl_d_link_beats_o, m * 4, 4));
                rdata_out   = get_field(dut.tl_d_data_o, m * 64, 64);
                for (int w = 0; w < 8; ++w) {
                    line_out[w] = get_field(dut.tl_d_line_o, m * 512 + w * 64, 64);
                }
            }

            step_env();
            cyc++;

            if (a_fire) a_sent = true;
            if (d_fire) {
                d_got = true;
                if (d_op == 4 || d_op == 5) {
                    mc[m].e_pend = true;
                    mc[m].e_sink = d_sink;
                    // Complete Channel E GrantAck
                    for (int k = 0; k < 4 && mc[m].e_pend; ++k) step_env();
                }
                break;
            }
        }
        dut.tl_a_valid_i = 0;
        return d_got ? cyc : -1;
    };

    // Seed memory across multiple banks (testing bijective XOR hash pa[6]^pa[12]^pa[18])
    for (int i = 0; i < B * 2; ++i) {
        uint64_t pa = 0x10000ULL + static_cast<uint64_t>(i) * 64ULL;
        uint64_t w[8];
        for (int k = 0; k < 8; ++k) w[k] = 0x1100000000000000ULL | (static_cast<uint64_t>(i) << 16) | (k * 4);
        mem.set_line(pa, w);
    }

    // 1. Master 0 AcquireBlock(NtoB) on page 0x10000 -> PRCT_PRIV_CORE(0) 0-probe direct toT!
    uint64_t rdata = 0, line[8] = {};
    uint8_t d_param = 0, beats = 0;
    int lat = do_tl_a(0, 6, 0, 0x10000ULL, 0, false, 0, rdata, line, d_param, beats);
    CHECK(lat > 0, "[%s] M0 AcquireBlock completed (lat=%d)", label, lat);
    CHECK(d_param == 0, "[%s] M0 private page granted toT (0) with 0 probes (got=%u)", label, d_param);
    CHECK(probe_count == 0, "[%s] M0 private page emitted 0 probes (got=%d)", label, probe_count);
    CHECK(line[0] == 0x1100000000000000ULL && line[7] == 0x110000000000001CULL,
          "[%s] M0 received exact 64B line", label);

    // Master 0 modifies line 0x10000 locally (dirty in L1!)
    mc[0].dirty = true;
    mc[0].addr  = 0x10000ULL;
    for (int k = 0; k < 8; ++k) mc[0].line[k] = 0xCAFE000000000000ULL | (k * 0x1111ULL);

    // 2. If M > 1: Highest master (M-1, testing non-pow2 master 5 on 6-core!) acquires 0x10000
    //    -> MUST trigger sound PRIV_CORE(0) -> RW_SHARED_UNC single-line Probe to M0,
    //    receive dirty ProbeAckData from M0, and return M0's modified 0xCAFE... data!
    if (M > 1) {
        int m_hi = M - 1;
        lat = do_tl_a(m_hi, 6, 1 /*NtoT*/, 0x10000ULL, 0, false, 0, rdata, line, d_param, beats);
        CHECK(lat > 0, "[%s] M%d AcquireBlock(NtoT) completed", label, m_hi);
        CHECK(probe_count == 1, "[%s] PRCT single-line targeted probe emitted exactly 1 probe (got=%d)",
              label, probe_count);
        CHECK(dirty_probeack_count == 1, "[%s] Dirty ProbeAckData conserved from M0 (got=%d)",
              label, dirty_probeack_count);
        CHECK(line[0] == 0xCAFE000000000000ULL && line[3] == 0xCAFE000000003333ULL,
              "[%s] M%d observed M0's exact dirty writeback (got=0x%llx)",
              label, m_hi, static_cast<unsigned long long>(line[3]));
    }

    // 3. Far Atomics: RV64A AMO_ADD + Zacas CAS on line 0x10040!
    uint64_t amo_pa = 0x10040ULL;
    lat = do_tl_a(0, 2 /*ARITH*/, 4 /*ADD*/, amo_pa, 0x100ULL, false, 0, rdata, line, d_param, beats);
    CHECK(lat > 0, "[%s] Far AMO_ADD completed", label);
    CHECK(rdata == 0x1100000000010000ULL, "[%s] Far AMO_ADD returned exact old value (0x%llx)",
          label, static_cast<unsigned long long>(rdata));
    // Verify Zacas CAS: expected matches 0x1100000000010100 -> swaps to 0x55555555AAAA0001!
    lat = do_tl_a(0, 3 /*LOGIC*/, 3, amo_pa, 0x55555555AAAA0001ULL, true, 0x1100000000010100ULL,
                  rdata, line, d_param, beats);
    CHECK(lat > 0 && rdata == 0x1100000000010100ULL,
          "[%s] Zacas CAS returned post-ADD value (0x%llx)", label, static_cast<unsigned long long>(rdata));
    // Read back to verify CAS wrote new value
    lat = do_tl_a(0, 4 /*GET*/, 0, amo_pa, 0, false, 0, rdata, line, d_param, beats);
    CHECK(lat > 0 && rdata == 0x55555555AAAA0001ULL,
          "[%s] Zacas CAS committed new value cleanly (0x%llx)", label, static_cast<unsigned long long>(rdata));

    // 4. 1-Cycle Atomic Barrier / Page-Epoch Broadcast (SFENCE.VMA / PG16K)
    dut.barrier_req_valid_i = 1;
    dut.barrier_req_kind_i  = 1;
    dut.barrier_req_ppn_i   = 0x10;
    dut.barrier_req_pg16k_i = 1;
    step_env();
    dut.barrier_req_valid_i = 0;
    CHECK(dut.page_inv_bcast_valid_o == 1 && dut.page_inv_epoch_o == 1 && dut.page_inv_pg16k_o == 1,
          "[%s] 1-cycle page_epoch broadcast fired (v=%u ep=%u pg16k=%u)",
          label, dut.page_inv_bcast_valid_o, dut.page_inv_epoch_o, dut.page_inv_pg16k_o);

    // 5. All banks report live SWMR & domain isolation healthy!
    uint32_t all_b = (1U << B) - 1U;
    CHECK(dut.bank_sentinel_swmr_ok_o == all_b && dut.bank_sentinel_dom_ok_o == all_b,
          "[%s] All %d banks report live SWMR & Dom-Iso OK", label, B);

    // Silence unused counter warnings cleanly
    (void)axi_wb_count;
}

// ============================================================================
// Suite 2 & 3: Single-Bank MoXOR 4:1 PTE Compression, ZERO_0B (0% SRAM CE),
// MoXOR-RAS Live MBIST 256-bit MBU Self-Healing, Clean RAW DBE Miss-Refetch,
// and Pod-Elastic 3-Cycle Local Fast-Lane!
// ============================================================================
static void run_moxor_compression_ras_fastlane_suite() {
    std::printf("--- Suite 2 & 3: MoXOR 4:1 PTE, ZERO_0B, MoXOR-RAS 256b MBU, Pod-Elastic 3c ---\n");
    Vmoxor_bank dut;
    AxiBackingMem mem;

    auto reset_dut = [&]() {
        dut.rst_i = 1;
        dut.test_en_i = 0;
        dut.ras_mode_i = 0;
        dut.strict_dom_iso_i = 1;
        dut.const_lat_en_i = 1;
        dut.opt_local_tpl_en_i = 1;
        dut.pod_fused_en_i = 0;
        dut.pod_home_master_i = 0;
        dut.pod_mode_rebind_i = 0;
        dut.pod_rebind_owner_i = 0;
        dut.tpl64_wr_valid_i = 0;
        dut.tpl64_wr_dom_i = 0;
        dut.tpl64_wr_idx_i = 0;
        dut.tpl64_wr_data_i = 0;
        dut.tpl512_wr_valid_i = 0;
        dut.tpl512_wr_dom_i = 0;
        dut.tpl512_wr_idx_i = 0;
        clear_wide(dut.tpl512_wr_data_i);
        dut.dom_flush_valid_i = 0;
        dut.dom_flush_id_i = 0;
        dut.barrier_req_valid_i = 0;
        dut.barrier_req_kind_i = 0;
        dut.barrier_req_ppn_i = 0;
        dut.barrier_req_pg16k_i = 0;
        dut.barrier_req_exec_i = 0;
        dut.ztso_snoop_busy_i = 0;

        dut.tl_a_valid_i = 0;
        clear_wide(dut.tl_a_opcode_i);
        clear_wide(dut.tl_a_param_i);
        clear_wide(dut.tl_a_size_i);
        clear_wide(dut.tl_a_source_i);
        clear_wide(dut.tl_a_addr_i);
        clear_wide(dut.tl_a_mask_i);
        clear_wide(dut.tl_a_data_i);
        clear_wide(dut.tl_a_dom_i);
        dut.tl_a_pg16k_i = 0;
        dut.tl_a_cas_i = 0;
        clear_wide(dut.tl_a_cas_cmp_i);
        dut.tl_b_ready_i = 1;
        dut.tl_c_valid_i = 0;
        clear_wide(dut.tl_c_opcode_i);
        clear_wide(dut.tl_c_param_i);
        clear_wide(dut.tl_c_size_i);
        clear_wide(dut.tl_c_source_i);
        clear_wide(dut.tl_c_addr_i);
        clear_wide(dut.tl_c_line_i);
        clear_wide(dut.tl_c_dom_i);
        dut.tl_d_ready_i = 1;
        dut.tl_e_valid_i = 0;
        clear_wide(dut.tl_e_sink_i);

        dut.axi_arready_i = 1;
        dut.axi_rvalid_i = 0;
        dut.axi_rdata_i = 0;
        dut.axi_rresp_i = 0;
        dut.axi_rlast_i = 0;
        dut.axi_awready_i = 1;
        dut.axi_wready_i = 1;
        dut.axi_bvalid_i = 0;
        dut.axi_bresp_i = 0;

        dut.mbist_en_i = 0;
        dut.mbist_ce_i = 0;
        dut.mbist_we_i = 0;
        dut.mbist_sub_i = 0;
        dut.mbist_way_i = 0;
        dut.mbist_set_i = 0;
        clear_wide(dut.mbist_wdata_i);

        for (int i = 0; i < 4; ++i) {
            dut.clk_i = 0; dut.eval();
            dut.clk_i = 1; dut.eval();
        }
        dut.rst_i = 0;
        dut.clk_i = 0; dut.eval();
        dut.clk_i = 1; dut.eval();
    };

    reset_dut();

    bool r_act = false;
    uint64_t r_base = 0;
    int r_beat = 0;

    auto step_bank = [&]() {
        if (r_act) {
            dut.axi_rvalid_i = 1;
            int widx = ((r_base >> 3) + r_beat) & 7;
            dut.axi_rdata_i = mem.get_word((r_base & ~63ULL) + widx * 8);
            dut.axi_rlast_i = (r_beat == 7) ? 1 : 0;
        } else {
            dut.axi_rvalid_i = 0;
            dut.axi_rlast_i = 0;
        }
        dut.clk_i = 0;
        dut.eval();
        bool ar_fire = dut.axi_arvalid_o && dut.axi_arready_i;
        uint64_t ar_a = dut.axi_araddr_o;
        bool r_fire = dut.axi_rvalid_i && dut.axi_rready_o;
        dut.clk_i = 1;
        dut.eval();
        if (ar_fire) {
            r_act = true; r_base = ar_a; r_beat = 0;
        } else if (r_fire) {
            if (r_beat == 7) r_act = false;
            else r_beat++;
        }
    };

    // Helper: issue Get to bank & record latency, enc_mode, link_beats, active SRAM CE, RAS flags
    struct GetRes {
        int      lat = -1;
        uint64_t line[8] = {};
        uint8_t  enc_mode = 0;
        uint8_t  beats = 0;
        uint8_t  max_rd_ce = 0;
        bool     healed = false;
        bool     refetch = false;
        bool     fastlane = false;
    };

    auto do_get = [&](uint64_t addr, uint8_t dom) -> GetRes {
        GetRes res;
        bool a_sent = false;
        int cyc = 0;
        while (cyc < 120) {
            if (!a_sent) {
                dut.tl_a_valid_i = 1;
                set_field(dut.tl_a_opcode_i, 0, 3, 4); // GET
                set_field(dut.tl_a_param_i,  0, 3, 0);
                set_field(dut.tl_a_size_i,   0, 3, 3);
                set_field(dut.tl_a_source_i, 0, 4, 1);
                set_field(dut.tl_a_addr_i,   0, 48, addr);
                set_field(dut.tl_a_mask_i,   0, 8, 0xFF);
                set_field(dut.tl_a_dom_i,    0, 2, dom);
            } else {
                dut.tl_a_valid_i = 0;
            }
            dut.clk_i = 0;
            dut.eval();
            bool a_fire = !a_sent && (dut.tl_a_ready_o & 1U);
            bool d_fire = a_sent && dut.tl_d_valid_o;
            if (a_sent) {
                res.max_rd_ce |= static_cast<uint8_t>(dut.data_subbank_ce_o);
            }
            if (d_fire) {
                res.enc_mode = dut.tl_d_enc_mode_o;
                res.beats    = dut.tl_d_link_beats_o;
                get_w512(reinterpret_cast<const uint32_t*>(&dut.tl_d_line_o), res.line);
            }
            step_bank();
            if (dut.ras_mbu_healed_o) res.healed = true;
            if (dut.ras_refetch_o)    res.refetch = true;
            if (dut.pod_fastlane_hit_o) res.fastlane = true;
            if (a_sent || a_fire) cyc++;
            if (a_fire) a_sent = true;
            if (d_fire) { res.lat = cyc; break; }
        }
        dut.tl_a_valid_i = 0;
        step_bank();
        return res;
    };

    // Install domain-0 immutable T64[0][0] = Sv48/16KB PTE base template!
    dut.tpl64_wr_valid_i = 1;
    dut.tpl64_wr_dom_i   = 0;
    dut.tpl64_wr_idx_i   = 0;
    dut.tpl64_wr_data_i  = 0x00000000200000CFULL;
    step_bank();
    // Verify write-once immutability: second write to same slot MUST be rejected!
    dut.tpl64_wr_data_i  = 0xBADBADBADBADBAD0ULL;
    dut.clk_i = 0; dut.eval();
    CHECK(dut.tpl_wr_reject_o == 1, "Live T64 template mutation rejected by write-once guard");
    dut.tpl64_wr_valid_i = 0;
    step_bank();

    // Prepare 4 test cache lines:
    //   Line 0 (0x0000): ZERO_0B (all zeros)
    //   Line 1 (0x0040): Sv48/16KB PTE line (PPN bits [25:10] vary -> 4:1 TPL_XOR_16B!)
    //   Line 2 (0x0080): Incompressible RAW_64B line
    //   Line 3 (0x00C0): STAR_XOR_16B pointer line
    uint64_t zero_l[8] = {0,0,0,0,0,0,0,0};
    uint64_t pte_l[8];
    for (int k = 0; k < 8; ++k) pte_l[k] = 0x00000000200000CFULL | (static_cast<uint64_t>(0x100 + k * 0x17) << 10);
    uint64_t raw_l[8] = {
        0x123456789ABCDEF0ULL, 0xFEDCBA9876543210ULL, 0x0F1E2D3C4B5A6978ULL, 0xA1B2C3D4E5F60718ULL,
        0x9988776655443322ULL, 0x13579BDF2468ACE0ULL, 0xCAFEBABE11223344ULL, 0x55AA33CC77EE9911ULL
    };
    uint64_t star_l[8];
    for (int k = 0; k < 8; ++k) star_l[k] = 0xFFFFFFC080041200ULL | (k * 16);

    mem.set_line(0x0000ULL, zero_l);
    mem.set_line(0x0040ULL, pte_l);
    mem.set_line(0x0080ULL, raw_l);
    mem.set_line(0x00C0ULL, star_l);

    // Warm up ZERO_0B line then hit it -> verify enc_mode==0, link_beats==1, data_subbank_ce==0!
    auto r0_miss = do_get(0x0000ULL, 0);
    CHECK(r0_miss.lat > 0, "ZERO_0B cold fill succeeded");
    auto r0_hit = do_get(0x0000ULL, 0);
    CHECK(r0_hit.enc_mode == 0 && r0_hit.beats == 1 && r0_hit.max_rd_ce == 0,
          "ZERO_0B hit: mode=%u beats=%u DataSRAM_CE=0x%02x (0%% SRAM power!)",
          r0_hit.enc_mode, r0_hit.beats, r0_hit.max_rd_ce);

    // Warm up Sv48/16KB PTE line in PERF mode -> verify 4:1 TPL_XOR_16B (mode==2, beats==2, CE==0x03 = 2/8 subbanks!)
    auto r1_miss = do_get(0x0040ULL, 0);
    CHECK(r1_miss.lat > 0, "Sv48/16KB PTE cold fill succeeded");
    auto r1_hit = do_get(0x0040ULL, 0);
    CHECK(r1_hit.enc_mode == 2 && r1_hit.beats == 2 && r1_hit.max_rd_ce == 0x03,
          "4:1 Sv48 PTE hit: mode=%u beats=%u DataSRAM_CE=0x%02x (-75%% intra-way SRAM power!)",
          r1_hit.enc_mode, r1_hit.beats, r1_hit.max_rd_ce);
    CHECK(std::memcmp(r1_hit.line, pte_l, sizeof(pte_l)) == 0,
          "4:1 Sv48 PTE round-trip is 100%% bit-exact across all 512 bits");

    // Warm up STAR_XOR_16B line + test Pod-Elastic 3-cycle Fused Fast-Lane!
    dut.pod_fused_en_i    = 1;
    dut.pod_home_master_i = 0;
    auto r3_miss = do_get(0x00C0ULL, 0);
    CHECK(r3_miss.lat > 0, "STAR_XOR_16B cold fill succeeded");
    auto r3_hit = do_get(0x00C0ULL, 0);
    CHECK(r3_hit.enc_mode == 1 && r3_hit.beats == 2 && r3_hit.fastlane && r3_hit.lat < r1_hit.lat,
          "STAR_XOR_16B Pod-Elastic fast-lane hit: mode=%u beats=%u fastlane=%d lat=%d (normal=%d)",
          r3_hit.enc_mode, r3_hit.beats, r3_hit.fastlane, r3_hit.lat, r1_hit.lat);
    CHECK(std::memcmp(r3_hit.line, star_l, sizeof(star_l)) == 0,
          "STAR_XOR_16B round-trip bit-exact");
    dut.pod_fused_en_i = 0;

    // Switch to MoXOR-RAS (POD_DCLS = 2'b01) and refill Sv48 PTE line at 0x0140 (set 5, way 0)
    // -> stores H1 = ~rot64(H0) mirror inside the SAME 64B line!
    dut.ras_mode_i = 1; // POD_DCLS
    mem.set_line(0x0140ULL, pte_l);
    auto r_ras_fill = do_get(0x0140ULL, 0);
    CHECK(r_ras_fill.lat > 0, "MoXOR-RAS PTE fill succeeded (mirrored in same 64B line)");

    // LIVE MBIST 256-BIT MBU FAULT INJECTION into H0 (sub-banks 0..3, set 5, way 0)!
    // Inject a 2-bit SECDED DBE + multi-bit corruption into sub-bank 0 & 1 of H0!
    for (int sb = 0; sb < 4; ++sb) {
        dut.mbist_en_i  = 1;
        dut.mbist_ce_i  = 1;
        dut.mbist_we_i  = 0;
        dut.mbist_sub_i = sb;
        dut.mbist_way_i = 0;
        dut.mbist_set_i = 5;
        step_bank();
        // Flip 2 data bits in every 64b word of H0 (guaranteed SECDED DBE + massive MBU!)
        uint64_t lo = get_field(dut.mbist_rdata_o, 0, 64) ^ 0x0000000000000003ULL;
        uint64_t hi = get_field(dut.mbist_rdata_o, 64, 8);
        set_field(dut.mbist_wdata_i, 0, 64, lo);
        set_field(dut.mbist_wdata_i, 64, 8, hi);
        dut.mbist_we_i = 1;
        step_bank();
    }
    dut.mbist_en_i = 0;
    dut.mbist_ce_i = 0;
    dut.mbist_we_i = 0;
    step_bank();

    // Read back corrupted line 0x0140 -> MUST self-heal from H1 mirror in 0 extra cycles!
    auto r_ras_heal = do_get(0x0140ULL, 0);
    CHECK(r_ras_heal.healed && std::memcmp(r_ras_heal.line, pte_l, sizeof(pte_l)) == 0,
          "MoXOR-RAS survived live MBIST H0 MBU with 100%% bit-exact 512b recovery (healed=%d)!",
          r_ras_heal.healed);

    // Clean RAW_64B DBE -> self-healing miss-refetch!
    mem.set_line(0x0180ULL, raw_l); // set 6, way 0
    auto r_raw_fill = do_get(0x0180ULL, 0);
    CHECK(r_raw_fill.lat > 0, "Clean RAW_64B fill succeeded");
    // Inject 2-bit SECDED DBE into sub-bank 0 of set 6, way 0
    dut.mbist_en_i  = 1;
    dut.mbist_ce_i  = 1;
    dut.mbist_we_i  = 0;
    dut.mbist_sub_i = 0;
    dut.mbist_way_i = 0;
    dut.mbist_set_i = 6;
    step_bank();
    {
        uint64_t lo = get_field(dut.mbist_rdata_o, 0, 64) ^ 0x0000000000000003ULL;
        uint64_t hi = get_field(dut.mbist_rdata_o, 64, 8);
        set_field(dut.mbist_wdata_i, 0, 64, lo);
        set_field(dut.mbist_wdata_i, 64, 8, hi);
        dut.mbist_we_i = 1;
        step_bank();
    }
    dut.mbist_en_i = 0; dut.mbist_ce_i = 0; dut.mbist_we_i = 0;
    step_bank();

    auto r_raw_refetch = do_get(0x0180ULL, 0);
    CHECK(r_raw_refetch.refetch && std::memcmp(r_raw_refetch.line, raw_l, sizeof(raw_l)) == 0,
          "Clean RAW_64B SECDED DBE auto-converted to self-healing miss-refetch (refetch=%d)!",
          r_raw_refetch.refetch);
}

// ============================================================================
// Suite 4: Configurable 4-Tier Cluster Cross-Verification (CLUSTER_TMR D={0,2,4},
// PEER_CROSS_AUDIT MISR-64 Dynamic Fencing on 6-Core Cluster, POD_DCLS) +
// Coh-Sentinel Dual-Rail Live Invariant Capture!
// ============================================================================
static void run_xver_tmr_sentinel_suite() {
    std::printf("--- Suite 4: CLUSTER_TMR (D={0,2,4}), PEER_CROSS_AUDIT (6-Core), Coh-Sentinel ---\n");
    Vmoxor_xver xver;
    Vmoxor_sentinel sent;

    auto reset_both = [&]() {
        sent.safety_rst_n_i = 0;
        sent.sentinel_en_i = 1;
        sent.wdg_limit_i = 8;
        sent.bank_swmr_ok_i = 0xF;
        sent.bank_dom_ok_i = 0xF;
        sent.bank_ras_uncorr_i = 0;
        sent.bank_mshr_active_i = 0;
        sent.bank_tag_parity_err_i = 0;
        sent.bank_prct_parity_err_i = 0;
        sent.inj_fault_en_i = 0;
        sent.inj_fault_sel_i = 0;
        sent.inj_dualrail_seu_i = 0;

        xver.safety_rst_n_i = 0;
        xver.xver_mode_i = 2; // CLUSTER_TMR
        xver.skew_sel_i = 0;  // D=0
        xver.sentinel_fault_i = 0;
        xver.audit_check_i = 0;
        xver.audit_reset_i = 0;
        xver.audit_group_b_i = 0;
        xver.scrub_ack_i = 0;
        xver.core_valid_i = 0;
        xver.core_we_i = 0;
        clear_wide(xver.core_pc_i);
        clear_wide(xver.core_rd_i);
        clear_wide(xver.core_val_i);
        clear_wide(xver.core_addr_i);
        clear_wide(xver.core_data_i);
        clear_wide(xver.core_strb_i);
        xver.ras_log_rd_idx_i = 0;

        for (int i = 0; i < 3; ++i) {
            sent.clk_i = 0; xver.clk_i = 0; sent.eval(); xver.eval();
            sent.clk_i = 1; xver.clk_i = 1; sent.eval(); xver.eval();
        }
        sent.safety_rst_n_i = 1;
        xver.safety_rst_n_i = 1;
        sent.clk_i = 0; xver.clk_i = 0; sent.eval(); xver.eval();
        sent.clk_i = 1; xver.clk_i = 1; sent.eval(); xver.eval();
    };

    // 4A. CLUSTER_TMR with temporal skew D in {0, 2, 4} under single-slice Byzantine faults!
    const uint8_t skew_codes[3] = {0, 1, 2};
    const int     skew_d[3]     = {0, 2, 4};
    for (int si = 0; si < 3; ++si) {
        reset_both();
        xver.xver_mode_i = 2; // CLUSTER_TMR
        xver.skew_sel_i  = skew_codes[si];
        int D = skew_d[si];

        struct Golden { bool v, we; uint64_t pc, addr, data; uint8_t strb; };
        std::vector<Golden> hist(24);
        for (int t = 0; t < 24; ++t) {
            hist[t] = {true, (t & 1) != 0,
                       0x80000000ULL + t * 4ULL,
                       0x20000000ULL + t * 8ULL,
                       0xABCD000000000000ULL | (t * 0x12345ULL),
                       0xFF};
        }

        int masked_seen = 0;
        for (int t = 0; t < 20; ++t) {
            for (int s = 0; s < 3; ++s) {
                int idx = t - s * D;
                Golden g = (idx >= 0) ? hist[idx] : Golden{false, false, 0, 0, 0, 0};
                // Inject single-slice Byzantine fault per voted instruction idx (never 2 slices on same voted idx!)
                bool inj = (idx >= 1) && (s == (idx % 3));
                set_field(xver.core_valid_i, s, 1, inj ? !g.v : g.v);
                set_field(xver.core_we_i,    s, 1, inj ? !g.we : g.we);
                set_field(xver.core_pc_i,    s * 64, 64, inj ? (g.pc ^ 0xDEAD0000ULL) : g.pc);
                set_field(xver.core_addr_i,  s * 64, 64, inj ? (g.addr ^ 0xFFFFULL) : g.addr);
                set_field(xver.core_data_i,  s * 64, 64, inj ? (~g.data) : g.data);
                set_field(xver.core_strb_i,  s * 8,  8,  inj ? (g.strb ^ 0x55) : g.strb);
            }
            xver.clk_i = 0; xver.eval();
            if (t >= 2 * D + 1) {
                Golden exp = hist[t - 2 * D];
                CHECK(xver.vote_valid_o == exp.v && xver.vote_we_o == exp.we &&
                      xver.vote_pc_o == exp.pc && xver.vote_addr_o == exp.addr &&
                      xver.vote_data_o == exp.data && xver.vote_strb_o == exp.strb &&
                      !xver.bus_clamp_o && !xver.tmr_uncorr_fault_o,
                      "CLUSTER_TMR D=%d t=%d masked single-slice Byzantine fault in 0 stall cyc", D, t);
                if (xver.tmr_single_masked_o) masked_seen++;
            }
            xver.clk_i = 1; xver.eval();
        }
        CHECK(masked_seen > 0 && xver.tmr_scrub_req_o == 1 && xver.ras_log_total_cnt_o > 0,
              "CLUSTER_TMR D=%d logged %d masked SEUs & asserted online scrub request", D, masked_seen);
    }

    // 4B. PEER_CROSS_AUDIT (6-core cluster): rolling MISR-64 detects faulty core 4
    //     and dynamically fences ONLY core 4 while 5 healthy cores degrade gracefully!
    reset_both();
    xver.xver_mode_i = 3; // PEER_CROSS_AUDIT
    xver.skew_sel_i  = 0;
    for (int cyc = 0; cyc < 10; ++cyc) {
        xver.core_valid_i = 0x3F; // All 6 cores committing
        xver.core_we_i    = 0x3F;
        for (int c = 0; c < 6; ++c) {
            uint64_t val = 0x10000000ULL + cyc * 0x111ULL;
            if (c == 4 && cyc == 6) val ^= 0x0000000000010000ULL; // Silent data corruption on core 4!
            set_field(xver.core_pc_i,   c * 64, 64, 0x80001000ULL + cyc * 4ULL);
            set_field(xver.core_rd_i,   c * 5,  5,  (cyc & 31));
            set_field(xver.core_val_i,  c * 64, 64, val);
            set_field(xver.core_addr_i, c * 64, 64, 0x40000000ULL + cyc * 8ULL);
            set_field(xver.core_data_i, c * 64, 64, val);
            set_field(xver.core_strb_i, c * 8,  8,  0xFF);
        }
        xver.clk_i = 0; xver.eval();
        xver.clk_i = 1; xver.eval();
    }
    xver.core_valid_i  = 0;
    xver.audit_check_i = 1;
    xver.clk_i = 0; xver.eval();
    CHECK(xver.audit_mismatch_o == 1 && xver.core_fenced_o == 0x10 &&
          xver.active_core_mask_o == 0x2F && xver.core_bus_en_o == 0x2F,
          "PEER_CROSS_AUDIT 6-core MISR-64 dynamically fenced ONLY core 4 (fenced=0x%x active=0x%x)",
          xver.core_fenced_o, xver.active_core_mask_o);
    xver.clk_i = 1; xver.eval();
    xver.audit_check_i = 0;

    // 4C. Coh-Sentinel Dual-Rail Same-Cycle Bus Clamp Capture
    reset_both();
    CHECK(!sent.sentinel_fault_o && !sent.bus_clamp_o && sent.err_dr_o == 1,
          "Coh-Sentinel starts healthy (err_dr=01)");
    // Inject SWMR violation on bank 2 -> MUST clamp on the EXACT SAME CYCLE!
    sent.bank_swmr_ok_i = 0xB; // Bank 2 = 0
    sent.clk_i = 0; sent.eval();
    xver.sentinel_fault_i = sent.sentinel_fault_o;
    xver.clk_i = 0; xver.eval();
    CHECK(sent.sentinel_fault_o == 1 && sent.bus_clamp_o == 1 &&
          sent.err_dr_o == 2 && (sent.fault_cause_mask_o & 0x01) &&
          (sent.fault_bank_mask_o == 0x4) && xver.bus_clamp_o == 1 && xver.core_bus_en_o == 0,
          "Coh-Sentinel caught Bank-2 SWMR violation & clamped cluster bus on SAME CYCLE!");

    // Test MSHR bounded-progress watchdog timeout
    reset_both();
    sent.wdg_limit_i = 6;
    sent.bank_mshr_active_i = 0x2; // Bank 1 stuck active
    for (int k = 0; k < 6; ++k) {
        sent.clk_i = 0; sent.eval();
        sent.clk_i = 1; sent.eval();
    }
    sent.clk_i = 0; sent.eval();
    CHECK(sent.sentinel_fault_o == 1 && (sent.fault_cause_mask_o & 0x08),
          "Coh-Sentinel MSHR watchdog expired on Bank 1 & asserted bus clamp!");
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);

    run_cluster_coherence_suite<Vmoxor_l2_1m, 1, 2>("1M_2B");
    run_cluster_coherence_suite<Vmoxor_l2_2m, 2, 2>("2M_2B");
    run_cluster_coherence_suite<Vmoxor_l2_4m, 4, 4>("4M_4B");
    run_cluster_coherence_suite<Vmoxor_l2_6m, 6, 4>("6M_3Pod_4B");
    run_cluster_coherence_suite<Vmoxor_l2_8m, 8, 8>("8M_8B");

    run_moxor_compression_ras_fastlane_suite();
    run_xver_tmr_sentinel_suite();

    std::printf("\n============================================================\n");
    std::printf("tb_l2_moxor_cluster SUMMARY: %d PASSED, %d FAILED\n", g_pass, g_fail);
    std::printf("============================================================\n");
    return (g_fail == 0) ? 0 : 1;
}
