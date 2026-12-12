// SPDX-License-Identifier: Apache-2.0
// Sample counters immediately before a successful mcycle CSR writeback.
#ifdef PROF_TARGET_W8_POD
#include "Vw8_pod_top___024root.h"
#define POD(s) sim.dut.rootp->w8_pod_top__DOT__u_pod_core__DOT__i_pod__DOT__##s
#else
#include "Vw4_pod_top___024root.h"
#define POD(s) sim.dut.rootp->w4_pod_top__DOT__i_pod__DOT__##s
#endif
#define C0(s) POD(u_c0__DOT__##s)
struct Window {
  std::array<uint32_t, 10> counts{};
  void observe(PodProfSim& sim) {
    if (C0(sys_wb_valid) && C0(sys_csr_reads_q) && C0(sys_csr_addr_q) == 0xb00) {
      std::printf("WIN %llu", (unsigned long long)C0(u_csr__DOT__mcycle_q));
      for (int i = 0; i < 28; i++) std::printf(" %u", ReadFlatWord32(sim.dut.c0_tma_pmu_flat_o, i));
      for (int i = 0; i < 7; i++) std::printf(" %u", ReadFlatWord32(sim.dut.pod_tma_pmu_flat_o, i));
      for (auto v: counts) std::printf(" %u", v);
      std::printf("\n");
      std::fflush(stdout);
    }
    counts[0] += C0(u_sq__DOT__g_st__DOT__count_q) == 24;
    counts[1] += C0(st_fifo_cnt_q) == 24;
    counts[2] += !C0(sq_alloc_ready);
    counts[3] += C0(br_rec_fire_c);
    counts[4] += C0(u_sq__DOT__g_st__DOT__count_q);
    counts[5] += C0(st_fifo_cnt_q);
#ifdef REVIEW_DONOR
    const bool serial = C0(g_pod_donor_clu_top__DOT__pod_serial_br_phase_c);
    const auto issued = __builtin_popcount(POD(c0_m_ins0_valid_w) & POD(c0_m_room0_c)) +
                        __builtin_popcount(POD(c0_m_ins1_valid_w) & POD(c0_m_room1_c));
    counts[6] += serial;
    counts[7] += issued;
    counts[8] += serial ? issued : 0;
    counts[9] += serial && ((POD(c0_m_room0_c) & POD(c0_m_room1_c)) == 3);
#endif
  }
};
#undef POD
#undef C0
