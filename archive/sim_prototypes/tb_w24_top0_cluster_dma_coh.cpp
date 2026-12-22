// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w24_top0_cluster_dma_coh.cpp
// Comprehensive Directed Silicon-Closure Verification Suite for Wave 24 Track
// R12 (FINAL TOP-0 SILICON BLOCKER: Cluster / Pod / VirtIO-DMA / SBA / Svpbmt
// / Zicbom / Multi-Cluster Snoop Coherence Closure).
//
// Compile-Time Modes (all clean C++17, Verilator 5.052):
//   1. `-DTB_MODE_UNIT` (default):
//      Links `Vw4_chimera_mpu_tilelink_bridge` (TL_C_BURST64_EN=1) +
//      `Vmosaic_l2_coh_dir` (NUM_MASTERS=4, NUM_BANKS=2):
//        T1 [P0-8]  Bridge B-Probe dirty WB-L1D hold (`ztso_snoop_busy_i`) +
//                   8-beat Channel-C `ProbeAckData` capture (0 Channel-A deadlock)
//        T2 [P0-12] Scoped `pod_mode_rebind` (`pod_rebind_old_mask_i=4'b0011`)
//                   rebinds Core 1 -> Core 0 while preserving Core 2 private page
//        T3 [P0-16] 2-Bank simultaneous `ztso_snoop` collision -> `_all=1` +
//                   2-Bank simultaneous `coh_inv_uoc` collision -> skid drains both
//   2. `-DTB_MODE_CLUSTER_2C`:
//      Links live `Vw4_cluster_top` (`2C/2B, POD_MODE_EN=0,
//      MOSAIC_L2_CLUSTER_AUDIT_PORTS`):
//        T4 [P0-10a] IMEM dirty-drain on cross-core self-modifying code / fence.i
//        T5 [P0-10b/d] WB-only exemption + DR_WAIT / same-cycle re-dirty safety
//        T6 [P0-10c] Watchdog 2047c timeout preserves dirty tracking & sets flag
//        T7 [P0-11]  128-bit Zacas `amocas.q` atomicity under contention & >32c lat
//        T8 [P0-17]  Cross-core `cbo.clean`, `cbo.flush`, `cbo.inval`
//        T9 [P0-18]  Coherent VirtIO DMA on WB-cached RAM + Svpbmt NC/IO L2 bypass
//                    & exact `AxCACHE={4'b0010, 4'b0000, 4'b1111}`
//        T10[P0-22]  Coherent Debug SBA RAM read/write via live JTAG->DTM->DM
//        T11[P1-1/3,P2-1] External multi-cluster snoop + L2 UOC + real Tag/PRCT
//                    parity error -> `mosaic_coh_sentinel` clamp & cause_mask[4:5]
//   3. `-DTB_MODE_CLUSTER_6C_POD`:
//      Links live `Vw4_cluster_top` (`6C/4B, POD_MODE_EN=1`):
//        T12[P0-9/12] Full 3-Pod WB-L1D intra-pod & cross-pod coherence + 6-core
//                    AMO barrier + live Pod 0 fusion toggle preserving Pod 1
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <string>
#include <type_traits>
#include <unordered_map>
#include <vector>

#if defined(TB_MODE_CLUSTER_2C) || defined(TB_MODE_CLUSTER_6C_POD)
#include "Vw4_cluster_top.h"
#ifdef W26_NC_AUDIT
#include "Vw4_cluster_top___024root.h"
#include <functional>
#include <tuple>
#endif
#else
#define TB_MODE_UNIT 1
#include "Vmosaic_l2_coh_dir.h"
#include "Vw4_chimera_mpu_tilelink_bridge.h"
#endif

double sc_time_stamp() { return 0.0; }

namespace {

int g_pass = 0;
int g_fail = 0;

void Check(bool cond, const std::string& msg) {
  if (cond) {
    ++g_pass;
  } else {
    ++g_fail;
    std::fprintf(stderr, "  [FAIL] %s\n", msg.c_str());
  }
}

void CheckEq(uint64_t got, uint64_t exp, const std::string& msg) {
  if (got == exp) {
    ++g_pass;
  } else {
    ++g_fail;
    std::fprintf(stderr, "  [FAIL] %s: got=0x%016llx exp=0x%016llx\n",
                 msg.c_str(),
                 static_cast<unsigned long long>(got),
                 static_cast<unsigned long long>(exp));
  }
}

// ============================================================================
// MODE 1: Unit Proofs on `w4_chimera_mpu_tilelink_bridge` + `mosaic_l2_coh_dir`
// ============================================================================
#ifdef TB_MODE_UNIT

template <std::size_t N>
void ClearWide(VlWide<N>& w) {
  for (std::size_t i = 0; i < N; ++i) w[i] = 0U;
}

template <std::size_t N>
void SetWideBits64(VlWide<N>& w, int bit_off, uint64_t val, int width) {
  for (int b = 0; b < width; ++b) {
    int pos = bit_off + b;
    int word = pos >> 5;
    int sh = pos & 31;
    if ((val >> b) & 1ULL) w[word] |= (1U << sh);
    else                   w[word] &= ~(1U << sh);
  }
}

template <std::size_t N>
uint64_t GetWideBits64(const VlWide<N>& w, int bit_off, int width) {
  uint64_t out = 0;
  for (int b = 0; b < width; ++b) {
    int pos = bit_off + b;
    int word = pos >> 5;
    int sh = pos & 31;
    if ((w[word] >> sh) & 1U) out |= (1ULL << b);
  }
  return out;
}

void RunT1BridgeBProbeDirtyDrain() {
  std::printf("--- [T1 / P0-8] TileLink Bridge B-Probe Dirty WB-L1D Flush ---\n");
  auto dut = std::make_unique<Vw4_chimera_mpu_tilelink_bridge>();
  auto tick = [&]() {
    dut->clk_i = 0; dut->eval();
    dut->clk_i = 1; dut->eval();
  };

  // Reset
  dut->rst_i = 1;
  dut->imem_req_valid_i = 0; dut->imem_req_addr_i = 0; dut->imem_req_size_i = 3;
  dut->imem_req_id_i = 0; dut->imem_req_epoch_i = 0; dut->imem_rsp_ready_i = 1;
  dut->dmem_req_valid_i = 0; dut->dmem_req_we_i = 0; dut->dmem_req_addr_i = 0;
  dut->dmem_req_size_i = 3; dut->dmem_req_wstrb_i = 0; dut->dmem_req_wdata_i = 0;
  dut->dmem_req_amo_i = 0; dut->dmem_req_amo_op_i = 0; dut->dmem_req_aq_i = 0;
  dut->dmem_req_rl_i = 0; dut->dmem_rsp_ready_i = 1;
  dut->ztso_snoop_busy_i = 0;
  dut->tl_a_ready_i = 0; // Deliberately stall Channel A to prove zero B->A deadlock!
  dut->tl_b_valid_i = 0; dut->tl_b_opcode_i = 0; dut->tl_b_param_i = 0;
  dut->tl_b_size_i = 6; dut->tl_b_source_i = 1; dut->tl_b_address_i = 0;
  dut->tl_b_mask_i = 0xFF; dut->tl_b_corrupt_i = 0;
  dut->tl_c_ready_i = 1;
  dut->tl_d_valid_i = 0; dut->tl_d_opcode_i = 0; dut->tl_d_param_i = 0;
  dut->tl_d_size_i = 3; dut->tl_d_source_i = 0; dut->tl_d_sink_i = 0;
  dut->tl_d_denied_i = 0; dut->tl_d_data_i = 0; dut->tl_d_corrupt_i = 0;
  dut->tl_e_ready_i = 1;
  for (int i = 0; i < 4; ++i) tick();
  dut->rst_i = 0;
  tick();

  // Part A: Clean B-Probe must pulse snoop_inv_valid_o and HOLD tl_c_valid_o while ztso_snoop_busy_i=1
  const uint64_t kPaClean = 0x80001000ULL;
  dut->tl_b_valid_i   = 1;
  dut->tl_b_opcode_i  = 6; // OP_B_PROBE_BLOCK
  dut->tl_b_param_i   = 2; // toN
  dut->tl_b_size_i    = 6; // 64B
  dut->tl_b_source_i  = 2;
  dut->tl_b_address_i = kPaClean;
  dut->eval();
  Check(dut->tl_b_ready_o == 1, "P0-8 clean: bridge ready for B-Probe");
  tick();
  dut->tl_b_valid_i = 0;

  // Cycle T+1: snoop_inv_valid_o MUST pulse = 1 and tl_c_valid_o MUST be 0!
  dut->ztso_snoop_busy_i = 0;
  dut->eval();
  Check(dut->snoop_inv_valid_o == 1 && dut->snoop_inv_pa_o == kPaClean,
        "P0-8 clean: snoop_inv_valid_o pulsed on T+1 with probed PA");
  Check(dut->tl_c_valid_o == 0, "P0-8 clean: ProbeAck held during snoop pulse");
  tick();

  // Cycles T+2..T+9: Core raises ztso_snoop_busy_i=1 -> ProbeAck MUST stay held!
  bool premature_c = false;
  for (int c = 0; c < 8; ++c) {
    dut->ztso_snoop_busy_i = 1;
    dut->eval();
    if (dut->tl_c_valid_o) premature_c = true;
    tick();
  }
  Check(!premature_c, "P0-8 clean: ProbeAck strictly held while ztso_snoop_busy_i==1");

  // Drop ztso_snoop_busy_i=0 -> ProbeAck (opcode=4) must now fire!
  dut->ztso_snoop_busy_i = 0;
  tick();
  dut->eval();
  Check(dut->tl_c_valid_o == 1 && dut->tl_c_opcode_o == 4,
        "P0-8 clean: ProbeAck (opcode=4) fires cleanly after ztso_snoop_busy_i==0");
  tick();

  // Part B: Dirty WB-L1D B-Probe while Channel A is completely stalled (tl_a_ready_i=0)!
  const uint64_t kPaDirty = 0x80002000ULL;
  std::array<uint64_t, 8> exp_line = {
      0xD177000011111111ULL, 0xD177000122222222ULL, 0xD177000233333333ULL, 0xD177000344444444ULL,
      0xD177000455555555ULL, 0xD177000566666666ULL, 0xD177000677777777ULL, 0xD177000788888888ULL};

  dut->tl_b_valid_i   = 1;
  dut->tl_b_opcode_i  = 6;
  dut->tl_b_param_i   = 2;
  dut->tl_b_size_i    = 6;
  dut->tl_b_source_i  = 3;
  dut->tl_b_address_i = kPaDirty;
  dut->eval();
  Check(dut->tl_b_ready_o == 1, "P0-8 dirty: bridge accepts dirty B-Probe");
  tick();
  dut->tl_b_valid_i = 0;

  // T+1 snoop pulse
  dut->eval();
  Check(dut->snoop_inv_valid_o == 1 && dut->snoop_inv_pa_o == kPaDirty,
        "P0-8 dirty: snoop_inv_valid_o pulsed");
  tick();

  // Core asserts ztso_snoop_busy_i=1 and streams 8 WB-L1D writeback beats into dmem_req_*
  bool saw_tl_a = false;
  bool premature_dirty_c = false;
  int wb_rsp_cnt = 0;
  for (int b = 0; b < 8; ++b) {
    dut->ztso_snoop_busy_i = 1;
    dut->dmem_req_valid_i  = 1;
    dut->dmem_req_we_i     = 1;
    dut->dmem_req_amo_i    = 0;
    dut->dmem_req_wstrb_i  = 0xFF;
    dut->dmem_req_size_i   = 3;
    dut->dmem_req_addr_i   = kPaDirty + static_cast<uint64_t>(b) * 8ULL;
    dut->dmem_req_wdata_i  = exp_line[b];
    dut->eval();
    Check(dut->dmem_req_ready_o == 1,
          "P0-8 dirty: WB beat " + std::to_string(b) + " intercepted by bridge");
    if (dut->tl_a_valid_o) saw_tl_a = true;
    if (dut->tl_c_valid_o) premature_dirty_c = true;
    tick();
    dut->dmem_req_valid_i = 0;
    dut->eval();
    if (dut->dmem_rsp_valid_o && !dut->dmem_rsp_fault_o) ++wb_rsp_cnt;
    if (dut->tl_a_valid_o) saw_tl_a = true;
    if (dut->tl_c_valid_o) premature_dirty_c = true;
    tick();
  }
  Check(!saw_tl_a, "P0-8 dirty: ZERO Channel A traffic during B-Probe WB drain (no B->A deadlock)");
  Check(!premature_dirty_c, "P0-8 dirty: ProbeAckData held until ztso_snoop_busy_i==0");
  CheckEq(wb_rsp_cnt, 8, "P0-8 dirty: all 8 WB beats received immediate dmem_rsp");

  // Core finishes snoop drain (ztso_snoop_busy_i=0) -> expect 8-beat ProbeAckData (opcode=5)!
  dut->ztso_snoop_busy_i = 0;
  std::vector<uint64_t> got_beats;
  bool all_op5_sz6 = true;
  for (int cyc = 0; cyc < 20 && got_beats.size() < 8; ++cyc) {
    tick();
    dut->eval();
    if (dut->tl_c_valid_o && dut->tl_c_ready_i) {
      if (dut->tl_c_opcode_o != 5 || dut->tl_c_size_o != 6) all_op5_sz6 = false;
      got_beats.push_back(dut->tl_c_data_o);
    }
  }
  Check(all_op5_sz6, "P0-8 dirty: all Channel-C beats have opcode=5 (ProbeAckData) size=6");
  CheckEq(got_beats.size(), 8, "P0-8 dirty: emitted exact 8-beat 64B ProbeAckData burst");
  for (int b = 0; b < 8 && b < static_cast<int>(got_beats.size()); ++b) {
    CheckEq(got_beats[b], exp_line[b], "P0-8 dirty: ProbeAckData beat " + std::to_string(b));
  }
}

void RunT2T3DirScopedRebindAndSidebandCollision() {
  std::printf("--- [T2 / P0-12 & T3 / P0-16] L2 Dir Scoped Pod Rebind & 2-Bank Sideband Collision ---\n");
  auto dut = std::make_unique<Vmosaic_l2_coh_dir>();
  constexpr int kM = 4;
  constexpr int kB = 2;
  constexpr int kPaW = 48;

  // Backing RAM per 64B line
  std::unordered_map<uint64_t, std::array<uint64_t, 8>> ram;

  // Per-bank simple AXI responder state
  struct BankAxi {
    bool r_act = false;
    uint64_t r_addr = 0;
    int r_beat = 0;
    int r_len = 0;
    bool w_act = false;
    uint64_t w_addr = 0;
    int w_beat = 0;
    bool b_pend = false;
  };
  BankAxi axi[kB];

  auto drive_idle = [&]() {
    dut->test_en_i = 0; dut->ras_mode_i = 0; dut->strict_dom_iso_i = 1;
    dut->const_lat_en_i = 0; dut->opt_local_tpl_en_i = 0;
    dut->pod_fused_en_i = 0; dut->pod_home_master_i = 0;
    dut->pod_mode_rebind_i = 0; dut->pod_rebind_owner_i = 0;
    dut->pod_rebind_old_mask_i = 0xF;
    dut->tpl64_wr_valid_i = 0; dut->tpl64_wr_dom_i = 0; dut->tpl64_wr_idx_i = 0; dut->tpl64_wr_data_i = 0;
    dut->tpl512_wr_valid_i = 0; dut->tpl512_wr_dom_i = 0; dut->tpl512_wr_idx_i = 0; ClearWide(dut->tpl512_wr_data_i);
    dut->dom_flush_valid_i = 0; dut->dom_flush_id_i = 0;
    dut->cmo_req_valid_i = 0; dut->cmo_req_all_i = 0; dut->cmo_req_op_i = 0; dut->cmo_req_pa_i = 0;
    dut->barrier_req_valid_i = 0; dut->barrier_req_kind_i = 0; dut->barrier_req_ppn_i = 0;
    dut->barrier_req_pg16k_i = 0; dut->barrier_req_exec_i = 0;
    dut->ztso_snoop_busy_i = 0;
    dut->bank_par_inj_err_i = 0;
    dut->tl_a_valid_i = 0; dut->tl_a_opcode_i = 0; dut->tl_a_param_i = 0; dut->tl_a_size_i = 0;
    dut->tl_a_source_i = 0; ClearWide(dut->tl_a_addr_i); dut->tl_a_mask_i = 0;
    ClearWide(dut->tl_a_data_i); dut->tl_a_dom_i = 0; dut->tl_a_pg16k_i = 0;
    dut->tl_a_cas_i = 0; ClearWide(dut->tl_a_cas_cmp_i);
    dut->tl_b_ready_i = 0xF;
    dut->tl_c_valid_i = 0; dut->tl_c_opcode_i = 0; dut->tl_c_param_i = 0; dut->tl_c_size_i = 0;
    dut->tl_c_source_i = 0; ClearWide(dut->tl_c_addr_i); ClearWide(dut->tl_c_line_i); dut->tl_c_dom_i = 0;
    dut->tl_d_ready_i = 0xF;
    dut->tl_e_valid_i = 0; dut->tl_e_sink_i = 0;
    dut->axi_arready_i = 0x3; dut->axi_rvalid_i = 0; ClearWide(dut->axi_rdata_i);
    dut->axi_rresp_i = 0; dut->axi_rlast_i = 0;
    dut->axi_awready_i = 0x3; dut->axi_wready_i = 0x3; dut->axi_bvalid_i = 0; dut->axi_bresp_i = 0;
  };

  int probe_cnt[kM] = {0, 0, 0, 0};
  bool saw_ztso_all_m0 = false;
  std::vector<uint64_t> uoc_pas;
  bool auto_probe_ack = true;
  struct PendingProbe { bool v = false; uint64_t addr = 0; uint8_t src = 0; };
  PendingProbe pend_pb[kM];
  struct PendingGrantAck { bool v = false; uint8_t sink = 0; };
  PendingGrantAck pend_e[kM];

  auto step = [&]() {
    // Drive AXI responses + auto ProbeAck/GrantAck before rising edge
    uint8_t rvalid = 0, rlast = 0, bvalid = 0;
    ClearWide(dut->axi_rdata_i);
    for (int b = 0; b < kB; ++b) {
      if (axi[b].r_act) {
        rvalid |= (1U << b);
        uint64_t base = axi[b].r_addr & ~63ULL;
        int idx = ((axi[b].r_addr >> 3) + axi[b].r_beat) & 7;
        uint64_t d = ram.count(base) ? ram[base][idx] : 0ULL;
        SetWideBits64(dut->axi_rdata_i, b * 64, d, 64);
        if (axi[b].r_beat == axi[b].r_len) rlast |= (1U << b);
      }
      if (axi[b].b_pend) bvalid |= (1U << b);
    }
    dut->axi_rvalid_i = rvalid;
    dut->axi_rlast_i  = rlast;
    dut->axi_bvalid_i = bvalid;

    uint8_t c_v = 0;
    uint32_t c_op = 0, c_param = 0, c_sz = 0, c_src = 0;
    ClearWide(dut->tl_c_addr_i);
    ClearWide(dut->tl_c_line_i);
    uint8_t e_v = 0;
    uint32_t e_sink = 0;
    for (int m = 0; m < kM; ++m) {
      if (auto_probe_ack && pend_pb[m].v) {
        c_v |= (1U << m);
        c_op |= (4U << (m * 3)); // OP_C_PROBE_ACK
        c_param |= (2U << (m * 3)); // TtoN
        c_sz |= (6U << (m * 3));
        c_src |= (static_cast<uint32_t>(pend_pb[m].src & 0xF) << (m * 4));
        SetWideBits64(dut->tl_c_addr_i, m * kPaW, pend_pb[m].addr, kPaW);
      }
      if (pend_e[m].v) {
        e_v |= (1U << m);
        e_sink |= (static_cast<uint32_t>(pend_e[m].sink & 0xF) << (m * 4));
      }
    }
    dut->tl_c_valid_i  = c_v;
    dut->tl_c_opcode_i = c_op;
    dut->tl_c_param_i  = c_param;
    dut->tl_c_size_i   = c_sz;
    dut->tl_c_source_i = c_src;
    dut->tl_e_valid_i  = e_v;
    dut->tl_e_sink_i   = e_sink;

    dut->clk_i = 0; dut->eval();

    // Sample combinational outputs prior to posedge
    if ((dut->ztso_snoop_valid_o & 1U) && (dut->ztso_snoop_all_o & 1U)) {
      saw_ztso_all_m0 = true;
    }
    if (dut->coh_inv_uoc_valid_o) {
      uoc_pas.push_back(dut->coh_inv_uoc_pa_o & ~63ULL);
    }

    // Track AXI & TL handshakes
    uint8_t ar_v = dut->axi_arvalid_o;
    uint8_t r_r  = dut->axi_rready_o;
    uint8_t aw_v = dut->axi_awvalid_o;
    uint8_t w_v  = dut->axi_wvalid_o;
    uint8_t w_l  = dut->axi_wlast_o;
    uint8_t b_r  = dut->axi_bready_o;
    uint8_t b_v_tl = dut->tl_b_valid_o;
    uint8_t c_r_tl = dut->tl_c_ready_o;
    uint8_t d_v_tl = dut->tl_d_valid_o;
    uint8_t e_r_tl = dut->tl_e_ready_o;

    uint64_t ar_addr_b[kB], aw_addr_b[kB], w_data_b[kB];
    uint8_t ar_len_b[kB], w_strb_b[kB];
    for (int b = 0; b < kB; ++b) {
      ar_addr_b[b] = GetWideBits64(dut->axi_araddr_o, b * kPaW, kPaW);
      ar_len_b[b]  = static_cast<uint8_t>((dut->axi_arlen_o >> (b * 8)) & 0xFFU);
      aw_addr_b[b] = GetWideBits64(dut->axi_awaddr_o, b * kPaW, kPaW);
      w_data_b[b]  = GetWideBits64(dut->axi_wdata_o, b * 64, 64);
      w_strb_b[b]  = static_cast<uint8_t>((dut->axi_wstrb_o >> (b * 8)) & 0xFFU);
    }
    uint64_t b_addr_m[kM];
    uint8_t b_src_m[kM], d_op_m[kM], d_sink_m[kM];
    for (int m = 0; m < kM; ++m) {
      b_addr_m[m] = GetWideBits64(dut->tl_b_addr_o, m * kPaW, kPaW);
      b_src_m[m]  = static_cast<uint8_t>((dut->tl_b_source_o >> (m * 4)) & 0xFU);
      d_op_m[m]   = static_cast<uint8_t>((dut->tl_d_opcode_o >> (m * 3)) & 0x7U);
      d_sink_m[m] = static_cast<uint8_t>((dut->tl_d_sink_o >> (m * 4)) & 0xFU);
    }

    dut->clk_i = 1; dut->eval();

    for (int b = 0; b < kB; ++b) {
      if (axi[b].r_act && ((r_r >> b) & 1U)) {
        if (axi[b].r_beat == axi[b].r_len) axi[b].r_act = false;
        else ++axi[b].r_beat;
      }
      if (((ar_v >> b) & 1U) && !axi[b].r_act) {
        axi[b].r_act  = true;
        axi[b].r_addr = ar_addr_b[b];
        axi[b].r_beat = 0;
        axi[b].r_len  = ar_len_b[b];
      }
      if (axi[b].b_pend && ((b_r >> b) & 1U)) axi[b].b_pend = false;
      if (((aw_v >> b) & 1U) && !axi[b].w_act) {
        axi[b].w_act  = true;
        axi[b].w_addr = aw_addr_b[b];
        axi[b].w_beat = 0;
      }
      if (axi[b].w_act && ((w_v >> b) & 1U)) {
        uint64_t base = axi[b].w_addr & ~63ULL;
        int idx = ((axi[b].w_addr >> 3) + axi[b].w_beat) & 7;
        uint64_t cur = ram[base][idx];
        uint64_t msk = 0;
        for (int k = 0; k < 8; ++k) if ((w_strb_b[b] >> k) & 1U) msk |= (0xFFULL << (k * 8));
        ram[base][idx] = (cur & ~msk) | (w_data_b[b] & msk);
        if ((w_l >> b) & 1U) { axi[b].w_act = false; axi[b].b_pend = true; }
        else ++axi[b].w_beat;
      }
    }
    for (int m = 0; m < kM; ++m) {
      if (((c_v >> m) & 1U) && ((c_r_tl >> m) & 1U)) pend_pb[m].v = false;
      if (((b_v_tl >> m) & 1U) && ((dut->tl_b_ready_i >> m) & 1U)) {
        pend_pb[m] = {true, b_addr_m[m], b_src_m[m]};
        ++probe_cnt[m];
      }
      if (((e_v >> m) & 1U) && ((e_r_tl >> m) & 1U)) pend_e[m].v = false;
      if (((d_v_tl >> m) & 1U) && (d_op_m[m] == 4 || d_op_m[m] == 5)) {
        pend_e[m] = {true, d_sink_m[m]};
      }
    }
  };

  auto issue_a = [&](int m, uint8_t opcode, uint8_t param, uint8_t size,
                     uint64_t pa, uint8_t mask, uint64_t data) -> bool {
    bool sent = false;
    bool done = false;
    for (int cyc = 0; cyc < 80; ++cyc) {
      dut->tl_a_valid_i  = sent ? 0 : (1U << m);
      dut->tl_a_opcode_i = static_cast<uint32_t>(opcode) << (m * 3);
      dut->tl_a_param_i  = static_cast<uint32_t>(param) << (m * 3);
      dut->tl_a_size_i   = static_cast<uint32_t>(size) << (m * 3);
      dut->tl_a_source_i = 1U << (m * 4);
      ClearWide(dut->tl_a_addr_i);
      SetWideBits64(dut->tl_a_addr_i, m * kPaW, pa, kPaW);
      dut->tl_a_mask_i   = static_cast<uint32_t>(mask) << (m * 8);
      ClearWide(dut->tl_a_data_i);
      SetWideBits64(dut->tl_a_data_i, m * 64, data, 64);
      dut->eval();
      bool acc = !sent && ((dut->tl_a_ready_o >> m) & 1U);
      bool rsp = ((dut->tl_d_valid_o >> m) & 1U);
      step();
      if (acc) sent = true;
      if (sent && rsp) { done = true; break; }
    }
    dut->tl_a_valid_i = 0;
    for (int i = 0; i < 4; ++i) step();
    return done;
  };

  // Reset directory
  drive_idle();
  dut->rst_i = 1;
  for (int i = 0; i < 4; ++i) { dut->clk_i = 0; dut->eval(); dut->clk_i = 1; dut->eval(); }
  dut->rst_i = 0;
  for (int i = 0; i < 2; ++i) step();

  // --- T2 [P0-12]: Scoped pod_mode_rebind ---
  // Use distinct PRCT indices (PPN[3:0] = 1, 2, 3) so all 3 pages stay simultaneously resident!
  // M0 acquires page 0x11000 (PRCT_PRIV_CORE owner=0)
  // M1 acquires page 0x12000 (PRCT_PRIV_CORE owner=1)
  // M2 acquires page 0x13000 (PRCT_PRIV_CORE owner=2, Pod 1!)
  Check(issue_a(0, 6 /*AcquireBlock*/, 0 /*NtoB*/, 6, 0x00011000ULL, 0xFF, 0), "P0-12 M0 acquire P0");
  Check(issue_a(1, 6 /*AcquireBlock*/, 0 /*NtoB*/, 6, 0x00012000ULL, 0xFF, 0), "P0-12 M1 acquire P1");
  Check(issue_a(2, 6 /*AcquireBlock*/, 0 /*NtoB*/, 6, 0x00013000ULL, 0xFF, 0), "P0-12 M2 acquire P2 (Pod 1)");

  // Pulse SCOPED pod_mode_rebind for Pod 0 (old_mask=4'b0011 -> new_owner=0)
  dut->pod_mode_rebind_i     = 1;
  dut->pod_rebind_owner_i    = 0;
  dut->pod_rebind_old_mask_i = 0x3; // ONLY Masters 0 & 1!
  step();
  dut->pod_mode_rebind_i     = 0;
  dut->pod_rebind_old_mask_i = 0xF;
  step();

  int pb_before_m0 = probe_cnt[0];
  int pb_before_m1 = probe_cnt[1];
  int pb_before_m2 = probe_cnt[2];

  // M0 accesses another line in M1's former page (0x12080 -> Bank 0, PRCT hit!) -> rebound to M0, 0 probes to M1!
  Check(issue_a(0, 4 /*Get*/, 0, 3, 0x00012080ULL, 0xFF, 0), "P0-12 M0 access rebound P1");
  CheckEq(probe_cnt[1] - pb_before_m1, 0, "P0-12: M1 page rebound to M0 (0 probes to M1)");

  // M2 accesses another line in its own Pod 1 page (0x13080 -> Bank 0, PRCT hit!) -> NOT hijacked to M0!
  Check(issue_a(2, 4 /*Get*/, 0, 3, 0x00013080ULL, 0xFF, 0), "P0-12 M2 access own Pod 1 P2");
  CheckEq(probe_cnt[0] - pb_before_m0, 0, "P0-12: M2 private page NOT hijacked to M0 (0 probes to M0)");

  // M0 writes to M2's Pod 1 page (0x13080 -> Bank 0) -> MUST probe M2 (proving M2 is still true PRCT owner!)
  Check(issue_a(0, 0 /*PutFull*/, 0, 3, 0x00013080ULL, 0xFF, 0x1234ULL), "P0-12 M0 write P2");
  Check((probe_cnt[2] - pb_before_m2) >= 1,
        "P0-12: M0 writing Pod 1 P2 still probes true owner M2");

  // --- T3 [P0-16]: 2-Bank Simultaneous Ztso & UOC Sideband Collision ---
  // Step 3a: M0 acquires L0 in Bank 0 (0x40000) and L1 in Bank 1 (0x40040)
  Check(issue_a(0, 6 /*AcquireBlock*/, 0, 6, 0x00040000ULL, 0xFF, 0), "P0-16 M0 acquire Bank 0 L0");
  Check(issue_a(0, 6 /*AcquireBlock*/, 0, 6, 0x00040040ULL, 0xFF, 0), "P0-16 M0 acquire Bank 1 L1");

  // Simultaneously issue PutFull from M1->Bank 0 (0x40000) and M2->Bank 1 (0x40040) on the EXACT same cycle!
  saw_ztso_all_m0 = false;
  bool s1 = false, s2 = false, d1 = false, d2 = false;
  for (int cyc = 0; cyc < 100 && !(d1 && d2); ++cyc) {
    uint8_t av = (s1 ? 0 : (1U << 1)) | (s2 ? 0 : (1U << 2));
    dut->tl_a_valid_i  = av;
    dut->tl_a_opcode_i = 0; // PutFull=0 for both M1 & M2
    dut->tl_a_param_i  = 0;
    dut->tl_a_size_i   = (3U << 3) | (3U << 6);
    dut->tl_a_source_i = (1U << 4) | (1U << 8);
    ClearWide(dut->tl_a_addr_i);
    SetWideBits64(dut->tl_a_addr_i, 1 * kPaW, 0x00040000ULL, kPaW);
    SetWideBits64(dut->tl_a_addr_i, 2 * kPaW, 0x00040040ULL, kPaW);
    dut->tl_a_mask_i   = (0xFFU << 8) | (0xFFU << 16);
    ClearWide(dut->tl_a_data_i);
    SetWideBits64(dut->tl_a_data_i, 1 * 64, 0xAAAABBBB00000001ULL, 64);
    SetWideBits64(dut->tl_a_data_i, 2 * 64, 0xCCCCDDDD00000002ULL, 64);
    dut->eval();
    bool a1 = !s1 && ((dut->tl_a_ready_o >> 1) & 1U);
    bool a2 = !s2 && ((dut->tl_a_ready_o >> 2) & 1U);
    bool r1 = ((dut->tl_d_valid_o >> 1) & 1U);
    bool r2 = ((dut->tl_d_valid_o >> 2) & 1U);
    step();
    if (a1) s1 = true;
    if (a2) s2 = true;
    if (s1 && r1) d1 = true;
    if (s2 && r2) d2 = true;
  }
  dut->tl_a_valid_i = 0;
  for (int i = 0; i < 6; ++i) step();
  Check(d1 && d2, "P0-16a: simultaneous 2-bank PutFull completed cleanly");
  Check(saw_ztso_all_m0, "P0-16a: 2-bank simultaneous ztso_snoop escalated to ztso_snoop_all_o[0]=1 (0 drops!)");

  // Step 3b: Simultaneous 2-bank UOC invalidation collision (0x55000 in Bank 0 & 0x55040 in Bank 1)
  // First allocate page 0x55 in BOTH Bank 0 & Bank 1 PRCT and mark exec_tracked via barrier_req!
  Check(issue_a(1, 4 /*Get*/, 0, 3, 0x00055000ULL, 0xFF, 0), "P0-16b populate Bank 0 PRCT for PPN 0x55");
  Check(issue_a(2, 4 /*Get*/, 0, 3, 0x00055040ULL, 0xFF, 0), "P0-16b populate Bank 1 PRCT for PPN 0x55");
  dut->barrier_req_valid_i = 1;
  dut->barrier_req_kind_i  = 0;
  dut->barrier_req_ppn_i   = 0x55ULL;
  dut->barrier_req_exec_i  = 1;
  step();
  dut->barrier_req_valid_i = 0;
  step();

  uoc_pas.clear();
  s1 = s2 = d1 = d2 = false;
  for (int cyc = 0; cyc < 100 && !(d1 && d2); ++cyc) {
    uint8_t av = (s1 ? 0 : (1U << 1)) | (s2 ? 0 : (1U << 2));
    dut->tl_a_valid_i  = av;
    dut->tl_a_opcode_i = 0; // PutFull
    dut->tl_a_param_i  = 0;
    dut->tl_a_size_i   = (3U << 3) | (3U << 6);
    dut->tl_a_source_i = (2U << 4) | (2U << 8);
    ClearWide(dut->tl_a_addr_i);
    SetWideBits64(dut->tl_a_addr_i, 1 * kPaW, 0x00055000ULL, kPaW);
    SetWideBits64(dut->tl_a_addr_i, 2 * kPaW, 0x00055040ULL, kPaW);
    dut->tl_a_mask_i   = (0xFFU << 8) | (0xFFU << 16);
    ClearWide(dut->tl_a_data_i);
    SetWideBits64(dut->tl_a_data_i, 1 * 64, 0x1111222233334444ULL, 64);
    SetWideBits64(dut->tl_a_data_i, 2 * 64, 0x5555666677778888ULL, 64);
    dut->eval();
    bool a1 = !s1 && ((dut->tl_a_ready_o >> 1) & 1U);
    bool a2 = !s2 && ((dut->tl_a_ready_o >> 2) & 1U);
    bool r1 = ((dut->tl_d_valid_o >> 1) & 1U);
    bool r2 = ((dut->tl_d_valid_o >> 2) & 1U);
    step();
    if (a1) s1 = true;
    if (a2) s2 = true;
    if (s1 && r1) d1 = true;
    if (s2 && r2) d2 = true;
  }
  dut->tl_a_valid_i = 0;
  for (int i = 0; i < 6; ++i) step();
  bool got_b0_uoc = std::find(uoc_pas.begin(), uoc_pas.end(), 0x00055000ULL) != uoc_pas.end();
  bool got_b1_uoc = std::find(uoc_pas.begin(), uoc_pas.end(), 0x00055040ULL) != uoc_pas.end();
  Check(d1 && d2, "P0-16b: simultaneous 2-bank UOC stores completed");
  Check(got_b0_uoc && got_b1_uoc,
        "P0-16b: BOTH Bank 0 (0x55000) & Bank 1 (0x55040) coh_inv_uoc pulses delivered via skid (0 drops!)");
}

#else  // CLUSTER MODES (`TB_MODE_CLUSTER_2C` or `TB_MODE_CLUSTER_6C_POD`)

// ============================================================================
// RV64IA + Zacas + Zicbom + Zifencei + Svpbmt Code Emitter
// ============================================================================
constexpr uint64_t kRamBase = 0x80000000ULL;
constexpr uint64_t kRamSize = 0x00100000ULL; // 1 MiB

constexpr uint32_t X0 = 0, RA = 1, SP = 2, T0 = 5, T1 = 6, T2 = 7,
                   S0 = 8, S1 = 9, A0 = 10, A1 = 11, A2 = 12, A3 = 13,
                   A4 = 14, A5 = 15, A6 = 16, A7 = 17, S2 = 18, S3 = 19,
                   S4 = 20, S5 = 21, S6 = 22, S7 = 23, S8 = 24, S9 = 25,
                   T3 = 28, T4 = 29, T5 = 30, T6 = 31;

constexpr uint32_t kCsrSatp     = 0x180;
constexpr uint32_t kCsrMstatus  = 0x300;
constexpr uint32_t kCsrMedeleg  = 0x302;
constexpr uint32_t kCsrMtvec    = 0x305;
constexpr uint32_t kCsrMenvcfg  = 0x30A;
constexpr uint32_t kCsrMepc     = 0x341;
constexpr uint32_t kCsrMcause   = 0x342;
constexpr uint32_t kCsrPmpcfg0  = 0x3A0;
constexpr uint32_t kCsrPmpaddr0 = 0x3B0;
constexpr uint32_t kCsrMhartid  = 0xF14;

constexpr uint64_t kPteV      = 1ULL << 0;
constexpr uint64_t kPteR      = 1ULL << 1;
constexpr uint64_t kPteW      = 1ULL << 2;
constexpr uint64_t kPteX      = 1ULL << 3;
constexpr uint64_t kPteA      = 1ULL << 6;
constexpr uint64_t kPteD      = 1ULL << 7;
constexpr uint64_t kPtePbmtNc = 1ULL << 61;
constexpr uint64_t kPtePbmtIo = 2ULL << 61;

constexpr uint64_t MakePte(uint64_t pa, uint64_t flags) {
  return (((pa >> 12) & 0xFFFFFFFFFFFULL) << 10) | flags;
}

struct RvBuf {
  std::vector<uint8_t>* ram;
  uint64_t pc;

  void W(uint32_t insn) {
    size_t off = static_cast<size_t>(pc - kRamBase);
    (*ram)[off + 0] = static_cast<uint8_t>(insn & 0xFFU);
    (*ram)[off + 1] = static_cast<uint8_t>((insn >> 8) & 0xFFU);
    (*ram)[off + 2] = static_cast<uint8_t>((insn >> 16) & 0xFFU);
    (*ram)[off + 3] = static_cast<uint8_t>((insn >> 24) & 0xFFU);
    pc += 4;
  }

  static uint32_t EncR(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t EncI(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
    return (static_cast<uint32_t>(imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t EncS(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) {
    uint32_t u = static_cast<uint32_t>(imm) & 0xFFFU;
    return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((u & 0x1FU) << 7) | op;
  }
  static uint32_t EncB(int32_t off, uint32_t rs2, uint32_t rs1, uint32_t f3) {
    uint32_t u = static_cast<uint32_t>(off);
    return (((u >> 12) & 1U) << 31) | (((u >> 5) & 0x3FU) << 25) | (rs2 << 20) |
           (rs1 << 15) | (f3 << 12) | (((u >> 1) & 0xFU) << 8) | (((u >> 11) & 1U) << 7) | 0x63U;
  }
  static uint32_t EncJ(int32_t off, uint32_t rd) {
    uint32_t u = static_cast<uint32_t>(off);
    return (((u >> 20) & 1U) << 31) | (((u >> 1) & 0x3FFU) << 21) | (((u >> 11) & 1U) << 20) |
           (((u >> 12) & 0xFFU) << 12) | (rd << 7) | 0x6FU;
  }

  static uint32_t Lui(uint32_t rd, uint32_t imm20) { return ((imm20 & 0xFFFFFU) << 12) | (rd << 7) | 0x37U; }
  static uint32_t Addi(uint32_t rd, uint32_t rs1, int32_t imm) { return EncI(imm, rs1, 0, rd, 0x13); }
  static uint32_t Slli(uint32_t rd, uint32_t rs1, uint32_t sh) { return EncI(static_cast<int32_t>(sh & 63U), rs1, 1, rd, 0x13); }
  static uint32_t Srli(uint32_t rd, uint32_t rs1, uint32_t sh) { return EncI(static_cast<int32_t>(sh & 63U), rs1, 5, rd, 0x13); }
  static uint32_t Add(uint32_t rd, uint32_t rs1, uint32_t rs2) { return EncR(0x00, rs2, rs1, 0, rd, 0x33); }
  static uint32_t Xor(uint32_t rd, uint32_t rs1, uint32_t rs2) { return EncR(0x00, rs2, rs1, 4, rd, 0x33); }
  static uint32_t Or(uint32_t rd, uint32_t rs1, uint32_t rs2)  { return EncR(0x00, rs2, rs1, 6, rd, 0x33); }
  static uint32_t Andi(uint32_t rd, uint32_t rs1, int32_t imm) { return EncI(imm, rs1, 7, rd, 0x13); }
  static uint32_t Lw(uint32_t rd, uint32_t rs1, int32_t imm)   { return EncI(imm, rs1, 2, rd, 0x03); }
  static uint32_t Lwu(uint32_t rd, uint32_t rs1, int32_t imm)  { return EncI(imm, rs1, 6, rd, 0x03); }
  static uint32_t Ld(uint32_t rd, uint32_t rs1, int32_t imm)   { return EncI(imm, rs1, 3, rd, 0x03); }
  static uint32_t Sb(uint32_t rs2, uint32_t rs1, int32_t imm)  { return EncS(imm, rs2, rs1, 0, 0x23); }
  static uint32_t Sh(uint32_t rs2, uint32_t rs1, int32_t imm)  { return EncS(imm, rs2, rs1, 1, 0x23); }
  static uint32_t Sw(uint32_t rs2, uint32_t rs1, int32_t imm)  { return EncS(imm, rs2, rs1, 2, 0x23); }
  static uint32_t Sd(uint32_t rs2, uint32_t rs1, int32_t imm)  { return EncS(imm, rs2, rs1, 3, 0x23); }
  static uint32_t Lbu(uint32_t rd, uint32_t rs1, int32_t imm)  { return EncI(imm, rs1, 4, rd, 0x03); }
  static uint32_t Lhu(uint32_t rd, uint32_t rs1, int32_t imm)  { return EncI(imm, rs1, 5, rd, 0x03); }
  static uint32_t Beq(uint32_t rs1, uint32_t rs2, int32_t off) { return EncB(off, rs2, rs1, 0); }
  static uint32_t Bne(uint32_t rs1, uint32_t rs2, int32_t off) { return EncB(off, rs2, rs1, 1); }
  static uint32_t Bltu(uint32_t rs1, uint32_t rs2, int32_t off){ return EncB(off, rs2, rs1, 6); }
  static uint32_t Jal(uint32_t rd, int32_t off)                { return EncJ(off, rd); }
  static uint32_t Jalr(uint32_t rd, uint32_t rs1, int32_t imm) { return EncI(imm, rs1, 0, rd, 0x67); }
  static uint32_t Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1){ return EncI(static_cast<int32_t>(csr), rs1, 1, rd, 0x73); }
  static uint32_t Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1){ return EncI(static_cast<int32_t>(csr), rs1, 2, rd, 0x73); }
  static uint32_t Fence()                                      { return 0x0330000FU; }
  static uint32_t FenceI()                                     { return 0x0000100FU; }
  static uint32_t SfenceVma()                                  { return EncR(0x09, 0, 0, 0, 0, 0x73); }
  static uint32_t Mret()                                       { return 0x30200073U; }
  static uint32_t Wfi()                                        { return 0x10500073U; }
  static uint32_t Nop()                                        { return Addi(X0, X0, 0); }
  static uint32_t AmoAddD(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    return (0U << 27) | (1U << 26) | (1U << 25) | (rs2 << 20) | (rs1 << 15) | (3U << 12) | (rd << 7) | 0x2FU;
  }
  static uint32_t AmoCasQ(uint32_t rd, uint32_t rs1, uint32_t rs2) {
    // RV64 Zacas: funct5=00101, aq=1, rl=1, funct3=100 (quadword 128b), opcode=0x2F
    return (5U << 27) | (1U << 26) | (1U << 25) | (rs2 << 20) | (rs1 << 15) | (4U << 12) | (rd << 7) | 0x2FU;
  }
  static uint32_t CboInval(uint32_t rs1) { return EncI(0x000, rs1, 2, 0, 0x0F); }
  static uint32_t CboClean(uint32_t rs1) { return EncI(0x001, rs1, 2, 0, 0x0F); }
  static uint32_t CboFlush(uint32_t rs1) { return EncI(0x002, rs1, 2, 0, 0x0F); }

  void Li32(uint32_t rd, uint32_t v) {
    uint32_t hi = ((v + 0x800U) >> 12) & 0xFFFFFU;
    int32_t  lo = static_cast<int32_t>(v & 0xFFFU);
    if (lo >= 0x800) lo -= 0x1000;
    W(Lui(rd, hi));
    if (lo != 0) W(Addi(rd, rd, lo));
    if (v & 0x80000000U) { W(Slli(rd, rd, 32)); W(Srli(rd, rd, 32)); }
  }

  void Li64(uint32_t rd, uint32_t tmp, uint64_t v) {
    uint32_t hi = static_cast<uint32_t>(v >> 32);
    uint32_t lo = static_cast<uint32_t>(v & 0xFFFFFFFFULL);
    if (hi == 0) { Li32(rd, lo); return; }
    Li32(rd, hi);
    W(Slli(rd, rd, 32));
    if (lo != 0) { Li32(tmp, lo); W(Or(rd, rd, tmp)); }
  }

  void PatchAt(uint64_t addr, uint32_t insn) {
    size_t off = static_cast<size_t>(addr - kRamBase);
    (*ram)[off + 0] = static_cast<uint8_t>(insn & 0xFFU);
    (*ram)[off + 1] = static_cast<uint8_t>((insn >> 8) & 0xFFU);
    (*ram)[off + 2] = static_cast<uint8_t>((insn >> 16) & 0xFFU);
    (*ram)[off + 3] = static_cast<uint8_t>((insn >> 24) & 0xFFU);
  }
};

struct AxiTxnLog {
  bool is_wr;
  uint64_t addr;
  uint8_t len;
  uint8_t cache;
  uint8_t size;
};

class ClusterSim {
 public:
  std::unique_ptr<Vw4_cluster_top> dut;
  std::vector<uint8_t> ram;
  uint64_t cycle = 0;

  // AXI4 Slave Controls
  bool stall_axi_aw = false;
  int  extra_rd_lat = 0;
  int  rd_lat_cnt   = 0;
  int  ar_count     = 0;
  std::vector<AxiTxnLog> axi_log;
#ifdef W26_NC_AUDIT
  // A separate, lane-aware device can claim the single outstanding read
  // and/or write channel. Ordinary bursts remain on the original RAM.
  std::function<void(bool&, bool&)> device;
#endif

  // Coherent VirtIO Backend (directly attached to cluster DMA/desc/used pins)
  bool virtio_en = false;
  std::vector<uint8_t> disk;
  struct VDesc { uint16_t id; uint64_t addr; uint32_t len; uint16_t flags; uint16_t next; };
  std::vector<VDesc> cur_chain;
  bool v_used_pend = false;
  uint16_t v_used_id = 0;
  uint32_t v_used_len = 0;
  bool v_dma_rsp_pend = false;
  uint64_t v_dma_rsp_rdata = 0;
  uint64_t v_last_dma_rd_addr = 0;
  uint64_t v_last_read_payload = 0;

  ClusterSim() : dut(std::make_unique<Vw4_cluster_top>()), ram(kRamSize, 0), disk(4096, 0) {}

  uint64_t RamRead64(uint64_t pa) const {
    if (pa < kRamBase || pa + 8 > kRamBase + ram.size()) return 0;
    uint64_t v = 0;
    std::memcpy(&v, &ram[pa - kRamBase], 8);
    return v;
  }

  void RamWrite64(uint64_t pa, uint64_t v, uint8_t strb = 0xFF) {
    if (pa < kRamBase || pa + 8 > kRamBase + ram.size()) return;
    size_t off = static_cast<size_t>(pa - kRamBase);
    for (int b = 0; b < 8; ++b) {
      if ((strb >> b) & 1U) ram[off + b] = static_cast<uint8_t>((v >> (b * 8)) & 0xFFU);
    }
  }

  void Reset(bool clear_ram = false) {
    if (clear_ram) std::fill(ram.begin(), ram.end(), 0);
    ar_active_ = false; aw_active_ = false; b_valid_ = false;
    v_used_pend = false; v_dma_rsp_pend = false; cur_chain.clear();
    axi_log.clear(); ar_count = 0; stall_axi_aw = false; extra_rd_lat = 0;
    cycle = 0;

    dut->rst_ni = 0;
    dut->safety_rst_n_i = 0;
    dut->rtc_rst_n_i = 0;
    dut->test_mode_i = 0;
    dut->dft_rst_bypass_i = 0;
    dut->cache_en_i = 1;
    dut->pg16k_en_i = 0;
    dut->ras_mode_i = 0;
    dut->xver_skew_sel_i = 0;
    dut->xver_audit_check_i = 0;
    dut->xver_audit_reset_i = 0;
    dut->xver_audit_group_b_i = 0;
    dut->xver_scrub_ack_i = 0;
    dut->xver_inj_core_mask_i = 0;
    dut->xver_inj_data_xor_i = 0;
    dut->sentinel_en_i = 1;
    dut->sentinel_wdg_limit_i = 0xFFF;
    dut->sentinel_inj_en_i = 0;
    dut->sentinel_inj_sel_i = 0;
    dut->sentinel_inj_dr_seu_i = 0;
    dut->pod_fuse_req_i = 0;
    dut->pod_split_req_i = 0;
    dut->uart_tx_ready_i = 1;
    dut->uart_rx_valid_i = 0;
    dut->uart_rx_data_i = 0;
    dut->ext_irq_src_i = 0;
    dut->jtag_tck_i = 0; dut->jtag_trst_n_i = 0; dut->jtag_tms_i = 1; dut->jtag_tdi_i = 0;
    dut->virtio_dma_req_ready_i = 1;
    dut->virtio_dma_rsp_valid_i = 0; dut->virtio_dma_rsp_rdata_i = 0; dut->virtio_dma_rsp_err_i = 0;
    dut->virtio_desc_ready_i = 1;
    dut->virtio_used_valid_i = 0; dut->virtio_used_queue_i = 0; dut->virtio_used_id_i = 0; dut->virtio_used_len_i = 0;
    dut->ext_snoop_inv_valid_i = 0; dut->ext_snoop_inv_all_i = 0; dut->ext_snoop_inv_pa_i = 0;
#ifdef TB_MODE_CLUSTER_2C
    dut->l2_tpl64_wr_valid_i = 0; dut->l2_tpl64_wr_idx_i = 0; dut->l2_tpl64_wr_data_i = 0;
    dut->l2_mbist_en_i = 0; dut->l2_mbist_bank_i = 0; dut->l2_mbist_ce_i = 0; dut->l2_mbist_we_i = 0;
    dut->l2_mbist_sub_i = 0; dut->l2_mbist_way_i = 0; dut->l2_mbist_set_i = 0;
    for (int i = 0; i < 4; ++i) dut->l2_mbist_wdata_i[i] = 0;
    dut->tlc_probe_dirty_i = 0;
    for (int i = 0; i < 32; ++i) dut->tlc_probe_wb_line_i[i] = 0;
    dut->tlc_rel_req_valid_i = 0; dut->tlc_rel_req_dirty_i = 0;
    dut->tlc_rel_req_param_i = 0; dut->tlc_rel_req_size_i = 0;
    for (int i = 0; i < 4; ++i) dut->tlc_rel_req_addr_i[i] = 0;
    for (int i = 0; i < 32; ++i) dut->tlc_rel_req_line_i[i] = 0;
    dut->tlc_c_stall_i = 0;
    dut->l2_bank_par_inj_err_i = 0;
#endif
    dut->m_axi_arready_i = 1; dut->m_axi_rvalid_i = 0; dut->m_axi_rid_i = 0;
    dut->m_axi_rdata_i = 0; dut->m_axi_rresp_i = 0; dut->m_axi_rlast_i = 0;
    dut->m_axi_awready_i = 1; dut->m_axi_wready_i = 1;
    dut->m_axi_bvalid_i = 0; dut->m_axi_bid_i = 0; dut->m_axi_bresp_i = 0;

    for (int i = 0; i < 8; ++i) { dut->clk_i = 0; dut->eval(); dut->clk_i = 1; dut->eval(); }
    dut->rst_ni = 1;
    dut->safety_rst_n_i = 1;
    dut->rtc_rst_n_i = 1;
    dut->jtag_trst_n_i = 1;
    for (int i = 0; i < 4; ++i) Tick();
  }

  void Tick() {
    // 1. Drive slave outputs based on registered state
    dut->m_axi_arready_i = ar_active_ ? 0 : 1;
    bool r_ready_now = ar_active_ && (rd_lat_cnt == 0);
    dut->m_axi_rvalid_i  = r_ready_now ? 1 : 0;
    dut->m_axi_rid_i     = ar_id_;
    dut->m_axi_rresp_i   = 0;
    if (r_ready_now) {
      uint64_t beat_addr = (ar_burst_ == 2)
          ? ((ar_addr_ & ~63ULL) | (((ar_addr_ + static_cast<uint64_t>(ar_beat_) * 8ULL)) & 63ULL))
          : (ar_addr_ + static_cast<uint64_t>(ar_beat_) * 8ULL);
      dut->m_axi_rdata_i = RamRead64(beat_addr & ~7ULL);
      dut->m_axi_rlast_i = (ar_beat_ == ar_len_) ? 1 : 0;
    } else {
      dut->m_axi_rdata_i = 0;
      dut->m_axi_rlast_i = 0;
    }

    dut->m_axi_awready_i = (!aw_active_ && !b_valid_ && !stall_axi_aw) ? 1 : 0;
    dut->m_axi_wready_i  = (aw_active_ && !stall_axi_aw) ? 1 : 0;
    dut->m_axi_bvalid_i  = b_valid_ ? 1 : 0;
    dut->m_axi_bid_i     = aw_id_;
    dut->m_axi_bresp_i   = 0;

    // VirtIO DMA + Used responder
    dut->virtio_dma_req_ready_i = v_dma_rsp_pend ? 0 : 1;
    dut->virtio_dma_rsp_valid_i = v_dma_rsp_pend ? 1 : 0;
    dut->virtio_dma_rsp_rdata_i = v_dma_rsp_rdata;
    dut->virtio_dma_rsp_err_i   = 0;
    dut->virtio_desc_ready_i    = 1;
    dut->virtio_used_valid_i    = (virtio_en && v_used_pend) ? 1 : 0;
    dut->virtio_used_queue_i    = 0;
    dut->virtio_used_id_i       = v_used_id;
    dut->virtio_used_len_i      = v_used_len;

    dut->clk_i = 0;
    dut->eval();

    bool device_read = false, device_write = false;
#ifdef W26_NC_AUDIT
    if (device) device(device_read, device_write);
#endif
    // Sample master requests prior to rising edge
    const uint8_t ar_size = dut->m_axi_arsize_o;
    const uint8_t aw_size = dut->m_axi_awsize_o;
    bool ar_fire = !device_read && dut->m_axi_arvalid_o && dut->m_axi_arready_i;
    uint64_t ar_addr_n = dut->m_axi_araddr_o;
    uint8_t ar_len_n   = dut->m_axi_arlen_o;
    uint8_t ar_burst_n = dut->m_axi_arburst_o;
    uint8_t ar_id_n    = dut->m_axi_arid_o;
    uint8_t ar_cache_n = dut->m_axi_arcache_o;
    bool r_fire = !device_read && dut->m_axi_rvalid_i && dut->m_axi_rready_o;

    bool aw_fire = !device_write && dut->m_axi_awvalid_o && dut->m_axi_awready_i;
    uint64_t aw_addr_n = dut->m_axi_awaddr_o;
    uint8_t aw_len_n   = dut->m_axi_awlen_o;
    uint8_t aw_id_n    = dut->m_axi_awid_o;
    uint8_t aw_cache_n = dut->m_axi_awcache_o;
    bool w_fire = !device_write && dut->m_axi_wvalid_o && dut->m_axi_wready_i;
    uint64_t w_data_n = dut->m_axi_wdata_o;
    uint8_t w_strb_n  = dut->m_axi_wstrb_o;
    bool w_last_n     = dut->m_axi_wlast_o;
    bool b_fire = !device_write && dut->m_axi_bvalid_i && dut->m_axi_bready_o;

    bool v_dma_fire = dut->virtio_dma_req_valid_o && dut->virtio_dma_req_ready_i;
    bool v_dma_we   = dut->virtio_dma_req_we_o;
    uint64_t v_dma_addr  = dut->virtio_dma_req_addr_o;
    uint8_t  v_dma_strb  = dut->virtio_dma_req_wstrb_o;
    uint64_t v_dma_wdata = dut->virtio_dma_req_wdata_o;
    bool v_dma_rsp_fire  = dut->virtio_dma_rsp_valid_i && dut->virtio_dma_rsp_ready_o;
    bool v_desc_fire     = virtio_en && dut->virtio_desc_valid_o && dut->virtio_desc_ready_i;
    VDesc vd_in{dut->virtio_desc_id_o, dut->virtio_desc_addr_o, dut->virtio_desc_len_o,
                dut->virtio_desc_flags_o, dut->virtio_desc_next_o};
    bool v_used_fire = virtio_en && dut->virtio_used_valid_i && dut->virtio_used_ready_o;

    dut->clk_i = 1;
    dut->eval();
    ++cycle;

    // Update AXI state
    if (ar_active_ && rd_lat_cnt > 0) --rd_lat_cnt;
    if (r_fire) {
      if (ar_beat_ == ar_len_) ar_active_ = false;
      else ++ar_beat_;
    }
    if (ar_fire) {
      ar_active_ = true;
      ar_addr_   = ar_addr_n;
      ar_len_    = ar_len_n;
      ar_burst_  = ar_burst_n;
      ar_id_     = ar_id_n;
      ar_beat_   = 0;
      ++ar_count;
      rd_lat_cnt = (extra_rd_lat > 0 && (ar_count % 4 == 0)) ? extra_rd_lat : 0;
      axi_log.push_back({false, ar_addr_n, ar_len_n, ar_cache_n, ar_size});
    }
    if (b_fire) b_valid_ = false;
    if (aw_fire) {
      aw_active_ = true;
      aw_addr_   = aw_addr_n;
      aw_len_    = aw_len_n;
      aw_id_     = aw_id_n;
      aw_beat_   = 0;
      axi_log.push_back({true, aw_addr_n, aw_len_n, aw_cache_n, aw_size});
    }
    if (w_fire) {
      RamWrite64((aw_addr_ & ~7ULL) + static_cast<uint64_t>(aw_beat_) * 8ULL, w_data_n, w_strb_n);
      if (w_last_n) { aw_active_ = false; b_valid_ = true; }
      else ++aw_beat_;
    }

    // Update Coherent VirtIO backend
    if (v_dma_rsp_fire) v_dma_rsp_pend = false;
    if (v_dma_fire) {
      if (v_dma_we) {
        RamWrite64(v_dma_addr, v_dma_wdata, v_dma_strb);
        v_dma_rsp_rdata = 0;
      } else {
        v_dma_rsp_rdata = RamRead64(v_dma_addr);
        v_last_dma_rd_addr = v_dma_addr & ~7ULL;
      }
      v_dma_rsp_pend = true;
    }
    if (v_used_fire) v_used_pend = false;
    if (v_desc_fire) {
      // mosaic_virtio_mmio emits head descriptor once; walk NEXT chain in coherent RAM!
      const uint64_t desc_table_pa =
          (v_last_dma_rd_addr - 8ULL) - (static_cast<uint64_t>(vd_in.id) * 16ULL);
      cur_chain.clear();
      cur_chain.push_back(vd_in);
      while ((cur_chain.back().flags & 1U) != 0U && cur_chain.size() < 8U) {
        uint16_t nxt = cur_chain.back().next;
        uint64_t ea  = desc_table_pa + static_cast<uint64_t>(nxt) * 16ULL;
        uint64_t lo  = RamRead64(ea);
        uint64_t hi  = RamRead64(ea + 8ULL);
        cur_chain.push_back(VDesc{
            nxt,
            lo,
            static_cast<uint32_t>(hi & 0xFFFFFFFFULL),
            static_cast<uint16_t>((hi >> 32) & 0xFFFFULL),
            static_cast<uint16_t>((hi >> 48) & 0xFFFFULL),
        });
      }
      if (cur_chain.size() >= 3) {
        // Process 3-descriptor VirtIO-blk chain directly against coherent backing RAM!
        // Note: w4_cluster_top drained WB-L1Ds + cleaned L2 BEFORE asserting virtio_desc_valid_o,
        // and will invalidate WB-L1Ds + L2 BEFORE forwarding virtio_used_valid_i!
        uint64_t hdr_pa  = cur_chain[0].addr;
        uint64_t data_pa = cur_chain[1].addr;
        uint32_t data_ln = cur_chain[1].len;
        uint64_t stat_pa = cur_chain[2].addr;
        uint32_t req_type = static_cast<uint32_t>(RamRead64(hdr_pa) & 0xFFFFFFFFULL);
        uint64_t sector   = RamRead64(hdr_pa + 8ULL);
        uint64_t d_off    = sector * 512ULL;
        if (req_type == 1U) {
          // WRITE: read dirty WB-L1D data that hardware flushed to RAM -> store into disk!
          v_last_read_payload = RamRead64(data_pa);
          for (uint32_t i = 0; i < data_ln && (d_off + i) < disk.size(); ++i) {
            disk[d_off + i] = ram[static_cast<size_t>(data_pa - kRamBase + i)];
          }
          ram[static_cast<size_t>(stat_pa - kRamBase)] = 0U; // VIRTIO_BLK_S_OK
          v_used_len = 1U;
        } else {
          // READ: copy disk sector -> RAM (cluster VUSED snoop will invalidate L1D/L2!)
          for (uint32_t i = 0; i < data_ln && (d_off + i) < disk.size(); ++i) {
            ram[static_cast<size_t>(data_pa - kRamBase + i)] = disk[d_off + i];
          }
          ram[static_cast<size_t>(stat_pa - kRamBase)] = 0U;
          v_used_len = data_ln + 1U;
        }
        v_used_id   = cur_chain[0].id;
        v_used_pend = true;
        cur_chain.clear();
      }
    }
  }

  // IEEE 1149.1 JTAG TAP -> Async DTM -> Debug DM Helpers
  uint8_t JtagStep(uint8_t tms, uint8_t tdi) {
    dut->jtag_tms_i = tms & 1U;
    dut->jtag_tdi_i = tdi & 1U;
    dut->jtag_tck_i = 0;
    for (int i = 0; i < 2; ++i) Tick();
    uint8_t tdo = dut->jtag_tdo_o & 1U;
    dut->jtag_tck_i = 1;
    for (int i = 0; i < 4; ++i) Tick();
    dut->jtag_tck_i = 0;
    for (int i = 0; i < 2; ++i) Tick();
    return tdo;
  }
  void JtagResetToRti() {
    for (int i = 0; i < 6; ++i) JtagStep(1, 0);
    JtagStep(0, 0);
  }
  void JtagWriteIr(uint8_t ir5) {
    JtagStep(1, 0); JtagStep(1, 0); JtagStep(0, 0); JtagStep(0, 0);
    for (int b = 0; b < 5; ++b) JtagStep((b == 4) ? 1 : 0, (ir5 >> b) & 1U);
    JtagStep(1, 0); JtagStep(0, 0);
  }
  uint64_t JtagShiftDr(uint64_t val, int bits) {
    JtagStep(1, 0); JtagStep(0, 0); JtagStep(0, 0);
    uint64_t out = 0;
    for (int b = 0; b < bits; ++b) {
      uint8_t bit = JtagStep((b == bits - 1) ? 1 : 0, static_cast<uint8_t>((val >> b) & 1ULL));
      out |= (static_cast<uint64_t>(bit) << b);
    }
    JtagStep(1, 0); JtagStep(0, 0);
    for (int i = 0; i < 4; ++i) JtagStep(0, 0);
    return out;
  }
  uint32_t DmiTxn(uint8_t addr7, uint32_t data32, uint8_t op2) {
    uint64_t pkt = (static_cast<uint64_t>(addr7 & 0x7FU) << 34) |
                   (static_cast<uint64_t>(data32) << 2) | (op2 & 3U);
    (void)JtagShiftDr(pkt, 41);
    for (int i = 0; i < 24; ++i) Tick();
    uint64_t rsp = JtagShiftDr(0ULL, 41);
    return static_cast<uint32_t>((rsp >> 2) & 0xFFFFFFFFULL);
  }
  void JtagInitDmi() {
    JtagResetToRti();
    JtagWriteIr(0x11U); // DMI
    (void)DmiTxn(0x10U, 0x1U, 2U); // dmcontrol.dmactive = 1
  }
  uint64_t SbaRead64(uint64_t addr) {
    // SBCS: sbreadonaddr=1 (bit 20), sbaccess=3 (64-bit, bits 19:17)
    (void)DmiTxn(0x38U, (1U << 20) | (3U << 17), 2U);
    (void)DmiTxn(0x3AU, static_cast<uint32_t>(addr >> 32), 2U);
    (void)DmiTxn(0x39U, static_cast<uint32_t>(addr & 0xFFFFFFFFULL), 2U);
    for (int p = 0; p < 40; ++p) {
      uint32_t sbcs = DmiTxn(0x38U, 0U, 1U);
      if (((sbcs >> 21) & 1U) == 0U) break; // sbbusy == 0
    }
    uint32_t hi = DmiTxn(0x3DU, 0U, 1U);
    uint32_t lo = DmiTxn(0x3CU, 0U, 1U);
    return (static_cast<uint64_t>(hi) << 32) | lo;
  }
  void SbaWrite64(uint64_t addr, uint64_t val) {
    // SBCS: sbreadonaddr=0, sbaccess=3 (64-bit)
    (void)DmiTxn(0x38U, (3U << 17), 2U);
    (void)DmiTxn(0x3AU, static_cast<uint32_t>(addr >> 32), 2U);
    (void)DmiTxn(0x39U, static_cast<uint32_t>(addr & 0xFFFFFFFFULL), 2U);
    (void)DmiTxn(0x3DU, static_cast<uint32_t>(val >> 32), 2U);
    (void)DmiTxn(0x3CU, static_cast<uint32_t>(val & 0xFFFFFFFFULL), 2U);
    for (int p = 0; p < 40; ++p) {
      uint32_t sbcs = DmiTxn(0x38U, 0U, 1U);
      if (((sbcs >> 21) & 1U) == 0U) break;
    }
  }

  template <typename T>
  static uint32_t FlatU32(const T& port, int idx) {
    if constexpr (std::is_integral_v<T>) {
      return static_cast<uint32_t>((static_cast<uint64_t>(port) >> (32 * idx)) & 0xFFFFFFFFULL);
    } else {
      return static_cast<uint32_t>(port[idx]);
    }
  }

  void DumpDbg(const char* tag) {
    uint64_t pc0 = (static_cast<uint64_t>(FlatU32(dut->core_arch_pc_flat_o, 1)) << 32) |
                   FlatU32(dut->core_arch_pc_flat_o, 0);
    uint64_t pc1 = (static_cast<uint64_t>(FlatU32(dut->core_arch_pc_flat_o, 3)) << 32) |
                   FlatU32(dut->core_arch_pc_flat_o, 2);
    std::printf("  [DBG %s] cyc=%llu pc0=0x%llx pc1=0x%llx ret0=%u ret1=%u mbox0=0x%llx mbox1=0x%llx clamp=%u sfault=%u smask=0x%02x hits=%u miss=%u pb=%u\n",
                tag,
                static_cast<unsigned long long>(cycle),
                static_cast<unsigned long long>(pc0),
                static_cast<unsigned long long>(pc1),
                static_cast<unsigned>(FlatU32(dut->core_commit_ctr_flat_o, 0)),
                static_cast<unsigned>(FlatU32(dut->core_commit_ctr_flat_o, 1)),
                static_cast<unsigned long long>(dut->mailbox0_o),
                static_cast<unsigned long long>(dut->mailbox1_o),
                static_cast<unsigned>(dut->cluster_bus_clamp_o),
                static_cast<unsigned>(dut->sentinel_fault_o),
                static_cast<unsigned>(dut->sentinel_cause_mask_o),
                static_cast<unsigned>(dut->l2_total_hits_o),
                static_cast<unsigned>(dut->l2_total_misses_o),
                static_cast<unsigned>(dut->l2_total_probes_o));
  }

 private:
  bool ar_active_ = false;
  uint64_t ar_addr_ = 0;
  uint8_t ar_len_ = 0, ar_burst_ = 0, ar_id_ = 0, ar_beat_ = 0;
  bool aw_active_ = false, b_valid_ = false;
  uint64_t aw_addr_ = 0;
  uint8_t aw_len_ = 0, aw_id_ = 0, aw_beat_ = 0;
};

#ifdef TB_MODE_CLUSTER_2C

// --- T4 [P0-10a]: IMEM Dirty Conflict (Cross-Core Self-Modifying Code) ---
void RunT4ImemDirtyConflict(ClusterSim& sim) {
  std::printf("--- [T4 / P0-10a] IMEM Dirty-Drain on Cross-Core Self-Modifying Code ---\n");
  std::fill(sim.ram.begin(), sim.ram.end(), 0);
  constexpr uint64_t kCodeDst  = 0x80006000ULL;
  constexpr uint64_t kFlagAddr = 0x80006100ULL;
  constexpr uint64_t kResAddr  = 0x80006140ULL;

  RvBuf b{&sim.ram, kRamBase};
  b.W(RvBuf::Csrrs(A0, kCsrMhartid, X0));
  uint64_t br_c1 = b.pc; b.W(RvBuf::Nop());

  // Core 0: write 4 RV64 instructions into WB-L1D at 0x80006000 (NO flush!), then flag=1
  // Function at 0x80006000: lui a0, 0x1337C; addi a0, a0, -0x111 (0x1337BEEF); jalr x0, ra, 0
  b.Li32(S0, static_cast<uint32_t>(kCodeDst));
  b.Li32(T0, RvBuf::Lui(A0, 0x1337CU));
  b.W(RvBuf::Sw(T0, S0, 0));
  b.Li32(T0, RvBuf::Addi(A0, A0, -0x111));
  b.W(RvBuf::Sw(T0, S0, 4));
  b.Li32(T0, RvBuf::Jalr(X0, RA, 0));
  b.W(RvBuf::Sw(T0, S0, 8));
  b.Li32(S1, static_cast<uint32_t>(kFlagAddr));
  b.W(RvBuf::Addi(T1, X0, 1));
  b.W(RvBuf::Sd(T1, S1, 0));
  // Core 0 spins cleanly (keeping kCodeDst dirty in Core 0's WB-L1D!)
  b.W(RvBuf::Jal(X0, 0));

  // Core 1: wait for flag==1, fence.i, call kCodeDst, write returned a0 to mailbox0 & kResAddr
  uint64_t c1_pc = b.pc;
  b.PatchAt(br_c1, RvBuf::Bne(A0, X0, static_cast<int32_t>(c1_pc - br_c1)));
  b.Li32(S1, static_cast<uint32_t>(kFlagAddr));
  uint64_t poll_pc = b.pc;
  b.W(RvBuf::Ld(T0, S1, 0));
  b.W(RvBuf::Beq(T0, X0, static_cast<int32_t>(poll_pc - b.pc)));
  b.W(RvBuf::FenceI());
  b.Li32(T2, static_cast<uint32_t>(kCodeDst));
  b.W(RvBuf::Jalr(RA, T2, 0));
  b.Li32(S2, static_cast<uint32_t>(kResAddr));
  b.W(RvBuf::Sd(A0, S2, 0));
  b.Li32(S3, 0x10020060U); // Cluster CSR mailbox0
  b.W(RvBuf::Sd(A0, S3, 0));
  b.W(RvBuf::Jal(X0, 0));

  sim.Reset(false);
  for (int i = 0; i < 12000 && sim.dut->mailbox0_o == 0; ++i) sim.Tick();
  CheckEq(sim.dut->mailbox0_o, 0x1337BEEFULL,
          "P0-10a: Core 1 IMEM drained Core 0 dirty WB-L1D & executed live code");
}

// --- T5 [P0-10b/d]: WB-Only Exemption + Same-Cycle / DR_WAIT Re-Dirty ---
void RunT5WbOnlyAndRedirty(ClusterSim& sim) {
  std::printf("--- [T5 / P0-10b,d] WB-Only Exemption & DR_WAIT Re-Dirty Safety ---\n");
  std::fill(sim.ram.begin(), sim.ram.end(), 0);
  constexpr uint64_t kLineA = 0x80007000ULL;
  constexpr uint64_t kLineB = 0x80007040ULL;
  constexpr uint64_t kLineD = 0x80007080ULL;
  constexpr uint64_t kGo    = 0x800070C0ULL;

  RvBuf b{&sim.ram, kRamBase};
  b.W(RvBuf::Csrrs(A0, kCsrMhartid, X0));
  uint64_t br_c1 = b.pc; b.W(RvBuf::Nop());

  // Core 0:
  //   Phase 1 (P0-10b): 16 ping-pong rounds: write A=i, wait B==i (never stale!)
  //   Phase 2 (P0-10d): tight stream writing D=1..48 while Core 1 reads continuously!
  b.Li32(S0, static_cast<uint32_t>(kLineA));
  b.Li32(S1, static_cast<uint32_t>(kLineB));
  b.Li32(S2, static_cast<uint32_t>(kLineD));
  b.W(RvBuf::Addi(T0, X0, 1));
  b.W(RvBuf::Addi(T1, X0, 17));
  uint64_t p0_loop = b.pc;
  b.W(RvBuf::Sd(T0, S0, 0));
  uint64_t p0_wt = b.pc;
  b.W(RvBuf::Ld(T2, S1, 0));
  b.W(RvBuf::Bne(T2, T0, static_cast<int32_t>(p0_wt - b.pc)));
  b.W(RvBuf::Addi(T0, T0, 1));
  b.W(RvBuf::Bne(T0, T1, static_cast<int32_t>(p0_loop - b.pc)));

  // Signal Phase 2 start
  b.Li32(S3, static_cast<uint32_t>(kGo));
  b.W(RvBuf::Addi(T3, X0, 1));
  b.W(RvBuf::Sd(T3, S3, 0));
  b.W(RvBuf::Addi(T0, X0, 1));
  b.W(RvBuf::Addi(T1, X0, 49));
  uint64_t s_loop = b.pc;
  b.W(RvBuf::Sd(T0, S2, 0));
  b.W(RvBuf::Addi(T0, T0, 1));
  b.W(RvBuf::Bne(T0, T1, static_cast<int32_t>(s_loop - b.pc)));
  b.W(RvBuf::Jal(X0, 0));

  // Core 1:
  uint64_t c1_pc = b.pc;
  b.PatchAt(br_c1, RvBuf::Bne(A0, X0, static_cast<int32_t>(c1_pc - br_c1)));
  b.Li32(S0, static_cast<uint32_t>(kLineA));
  b.Li32(S1, static_cast<uint32_t>(kLineB));
  b.Li32(S2, static_cast<uint32_t>(kLineD));
  b.W(RvBuf::Addi(T0, X0, 1));
  b.W(RvBuf::Addi(T1, X0, 17));
  uint64_t p1_loop = b.pc;
  uint64_t p1_wt = b.pc;
  b.W(RvBuf::Ld(T2, S0, 0));
  b.W(RvBuf::Bne(T2, T0, static_cast<int32_t>(p1_wt - b.pc)));
  b.W(RvBuf::Sd(T0, S1, 0));
  b.W(RvBuf::Addi(T0, T0, 1));
  b.W(RvBuf::Bne(T0, T1, static_cast<int32_t>(p1_loop - b.pc)));

  // Phase 2: wait for kGo==1, continuously read D, verify monotonic non-decreasing until 48!
  b.Li32(S3, static_cast<uint32_t>(kGo));
  uint64_t go_wt = b.pc;
  b.W(RvBuf::Ld(T3, S3, 0));
  b.W(RvBuf::Beq(T3, X0, static_cast<int32_t>(go_wt - b.pc)));
  b.W(RvBuf::Addi(S4, X0, 0)); // prev = 0
  b.W(RvBuf::Addi(S5, X0, 0)); // err  = 0
  b.W(RvBuf::Addi(T1, X0, 48));
  uint64_t rd_loop = b.pc;
  b.W(RvBuf::Ld(T2, S2, 0));
  uint64_t ok_br = b.pc; b.W(RvBuf::Nop()); // if !(T2 < S4) skip err
  b.W(RvBuf::Addi(S5, S5, 1));
  uint64_t ok_pc = b.pc;
  b.PatchAt(ok_br, RvBuf::Bne(S5, S5, 0)); // placeholder overwritten next line
  // Actually: bltu t2, s4, +8 -> if t2 < s4 then err++
  b.PatchAt(ok_br, RvBuf::Addi(X0, X0, 0)); // rebuild clean:
  b.pc = ok_br;
  b.W(RvBuf::Bltu(T2, S4, 8)); // if cur < prev -> jump to err++
  b.W(RvBuf::Jal(X0, 8));      // else skip err++
  b.W(RvBuf::Addi(S5, S5, 1));
  b.W(RvBuf::Addi(S4, T2, 0)); // prev = cur
  b.W(RvBuf::Bne(T2, T1, static_cast<int32_t>(rd_loop - b.pc)));

  b.Li32(S7, 0x10020068U); // mailbox1 = err count (0) + 0x100 (written BEFORE mailbox0!)
  b.W(RvBuf::Addi(S5, S5, 0x100));
  b.W(RvBuf::Sd(S5, S7, 0));
  b.Li32(S6, 0x10020060U); // mailbox0 = final value (48)
  b.W(RvBuf::Sd(S4, S6, 0));
  b.W(RvBuf::Jal(X0, 0));

  sim.Reset(false);
  for (int i = 0; i < 40000 && sim.dut->mailbox0_o == 0; ++i) sim.Tick();
  if (sim.dut->mailbox0_o == 0) sim.DumpDbg("T5");
  CheckEq(sim.dut->mailbox0_o, 48ULL, "P0-10b/d: final re-dirtied value 48 observed (0 lost re-dirties)");
  CheckEq(sim.dut->mailbox1_o, 0x100ULL, "P0-10d: 0 non-monotonic stale reads during continuous re-dirty");
}

// --- T6 [P0-10c]: DR_WAIT 2047c Watchdog Preserves Dirty Tracking ---
void RunT6WatchdogSafety(ClusterSim& sim) {
  std::printf("--- [T6 / P0-10c] DR_WAIT Watchdog Safety (Never Clears dirty_v_q) ---\n");
  std::fill(sim.ram.begin(), sim.ram.end(), 0);
  constexpr uint64_t kLineX = 0x80007400ULL;
  constexpr uint64_t kFlag  = 0x80007440ULL;
  constexpr uint64_t kMagic = 0xD1775AFECAFE0010ULL;

  RvBuf b{&sim.ram, kRamBase};
  b.W(RvBuf::Csrrs(A0, kCsrMhartid, X0));
  uint64_t br_c1 = b.pc; b.W(RvBuf::Nop());

  // Core 0: write kMagic into WB-L1D at kLineX, then set mailbox1=1 so TB knows dirty_v_q[0] is live!
  b.Li32(S0, static_cast<uint32_t>(kLineX));
  b.Li64(T0, T1, kMagic);
  b.W(RvBuf::Sd(T0, S0, 0));
  b.Li32(S1, 0x10020068U); // mailbox1
  b.W(RvBuf::Addi(T2, X0, 1));
  b.W(RvBuf::Sd(T2, S1, 0));
  b.W(RvBuf::Jal(X0, 0));

  // Core 1: wait for kFlag==1 (written via mailbox1 sync / spin delay), then read kLineX -> mailbox0
  uint64_t c1_pc = b.pc;
  b.PatchAt(br_c1, RvBuf::Bne(A0, X0, static_cast<int32_t>(c1_pc - br_c1)));
  b.Li32(S2, 0x10020068U); // poll mailbox1 == 2 (set by Core 1? No, spin ~400 cyc then read kLineX!)
  // Wait for mailbox1 == 1 via MMIO CSR read (doesn't touch RAM!)
  uint64_t wt_pc = b.pc;
  b.W(RvBuf::Ld(T0, S2, 0));
  b.W(RvBuf::Beq(T0, X0, static_cast<int32_t>(wt_pc - b.pc)));
  // Now read kLineX (which triggers DR_WAIT on Core 0!)
  b.Li32(S0, static_cast<uint32_t>(kLineX));
  b.W(RvBuf::Ld(T1, S0, 0));
  b.Li32(S3, 0x10020060U); // mailbox0 = loaded value
  b.W(RvBuf::Sd(T1, S3, 0));
  b.W(RvBuf::Jal(X0, 0));
  (void)kFlag;

  sim.Reset(false);
  // Wait until Core 0 signals mailbox1 == 1 (kLineX is now dirty in Core 0's WB-L1D!)
  for (int i = 0; i < 4000 && sim.dut->mailbox1_o == 0; ++i) sim.Tick();
  CheckEq(sim.dut->mailbox1_o, 1ULL, "P0-10c: Core 0 dirtied kLineX in WB-L1D");

  // Stall AXI writes so Core 0's WB-L1D drain cannot complete -> forces DR_WAIT 2047c timeout!
  sim.stall_axi_aw = true;
  bool saw_wdg = false;
  for (int i = 0; i < 3200; ++i) {
    sim.Tick();
    if (sim.dut->dr_wdg_timeout_obs_o) { saw_wdg = true; break; }
  }
  Check(saw_wdg, "P0-10c: DR_WAIT 2047c timeout raised sticky dr_wdg_timeout_obs_o=1");
  CheckEq(sim.dut->mailbox0_o, 0ULL, "P0-10c: Core 1 did NOT bypass with stale data after timeout!");

  // Release AXI writes -> Core 0 finishes draining and Core 1 MUST receive EXACT kMagic!
  sim.stall_axi_aw = false;
  for (int i = 0; i < 8000 && sim.dut->mailbox0_o == 0; ++i) sim.Tick();
  if (sim.dut->mailbox0_o == 0) sim.DumpDbg("T6");
  CheckEq(sim.dut->mailbox0_o, kMagic,
          "P0-10c: dirty tracking preserved across timeout -> Core 1 read exact kMagic!");
}

// --- T7 [P0-11]: 128-Bit Zacas `amocas.q` Atomicity Under Contention + >32c Latency ---
void RunT7AmocasQAtomicity(ClusterSim& sim) {
  std::printf("--- [T7 / P0-11] 128-bit Zacas amocas.q Atomicity (>32c AXI Latency) ---\n");
  std::fill(sim.ram.begin(), sim.ram.end(), 0);
  constexpr uint64_t kQuadAddr = 0x80008000ULL;
  constexpr uint64_t kMask     = 0xA5A55A5A12345678ULL;
  constexpr uint64_t kDoneCnt  = 0x80008080ULL;
  constexpr uint64_t kTornCnt  = 0x800080C0ULL;

  // Initialize {lo=0, hi=0 ^ kMask} in RAM
  sim.RamWrite64(kQuadAddr + 0, 0ULL);
  sim.RamWrite64(kQuadAddr + 8, kMask);

  // Both cores execute 20 atomic 128-bit amocas.q increments on kQuadAddr!
  // Pair registers: expected/old = (a2, a3), desired = (a4, a5) [even rd=a2(12), even rs2=a4(14)]
  RvBuf b{&sim.ram, kRamBase};
  b.Li32(S0, static_cast<uint32_t>(kQuadAddr));
  b.Li64(S1, T0, kMask);
  b.W(RvBuf::Addi(S2, X0, 20)); // iterations per core (2 * 20 = 40 total!)
  b.W(RvBuf::Addi(S3, X0, 0));  // torn count
  b.W(RvBuf::Ld(A2, S0, 0));    // initial guess lo
  b.W(RvBuf::Xor(A3, A2, S1));  // initial guess hi

  uint64_t retry_pc = b.pc;
  b.W(RvBuf::Addi(A4, A2, 1));  // new_lo = exp_lo + 1
  b.W(RvBuf::Xor(A5, A4, S1));  // new_hi = new_lo ^ kMask
  b.W(RvBuf::Addi(T3, A2, 0));  // save exp_lo
  b.W(RvBuf::Addi(T4, A3, 0));  // save exp_hi
  b.W(RvBuf::AmoCasQ(A2, S0, A4));
  // Check returned old pair {a2, a3}: MUST satisfy a3 == (a2 ^ kMask) (0 torn pairs!)
  b.W(RvBuf::Xor(T5, A2, S1));
  b.W(RvBuf::Beq(T5, A3, 8));
  b.W(RvBuf::Addi(S3, S3, 1));
  // Did CAS succeed? (returned a2==T3 && a3==T4)
  b.W(RvBuf::Bne(A2, T3, static_cast<int32_t>(retry_pc - b.pc)));
  b.W(RvBuf::Bne(A3, T4, static_cast<int32_t>(retry_pc - b.pc)));
  // Succeeded: next guess = {a4, a5}
  b.W(RvBuf::Addi(A2, A4, 0));
  b.W(RvBuf::Addi(A3, A5, 0));
  b.W(RvBuf::Addi(S2, S2, -1));
  b.W(RvBuf::Bne(S2, X0, static_cast<int32_t>(retry_pc - b.pc)));

  // Accumulate torn count & done barrier via amoadd.d
  b.Li32(S4, static_cast<uint32_t>(kTornCnt));
  b.W(RvBuf::AmoAddD(X0, S4, S3));
  b.Li32(S5, static_cast<uint32_t>(kDoneCnt));
  b.W(RvBuf::Addi(T0, X0, 1));
  b.W(RvBuf::AmoAddD(T1, S5, T0));
  // Wait for both cores (T1+1 == 2)
  b.W(RvBuf::Addi(T2, X0, 2));
  uint64_t bar_wt = b.pc;
  b.W(RvBuf::Ld(T1, S5, 0));
  b.W(RvBuf::Bne(T1, T2, static_cast<int32_t>(bar_wt - b.pc)));

  // Core 0 writes final {lo, torn} to mailboxes
  b.W(RvBuf::Csrrs(A0, kCsrMhartid, X0));
  b.W(RvBuf::Bne(A0, X0, 28));
  b.W(RvBuf::Ld(T3, S0, 0));
  b.W(RvBuf::Ld(T4, S0, 8));
  b.W(RvBuf::Ld(T5, S4, 0));
  b.Li32(S6, 0x10020060U);
  b.W(RvBuf::Sd(T4, S6, 8)); // mailbox1 = final hi (written BEFORE mailbox0!)
  b.W(RvBuf::Sd(T3, S6, 0)); // mailbox0 = final lo
  b.W(RvBuf::Jal(X0, 0));

  sim.Reset(false);
  sim.extra_rd_lat = 40; // >32-cycle AXI latency to prove old 32c timeout is gone!
  for (int i = 0; i < 120000 && sim.dut->mailbox0_o == 0; ++i) sim.Tick();
  if (sim.dut->mailbox0_o == 0) sim.DumpDbg("T7");
  CheckEq(sim.dut->mailbox0_o, 40ULL, "P0-11: 2C x 20 amocas.q exact atomic count = 40");
  CheckEq(sim.dut->mailbox1_o, 40ULL ^ kMask, "P0-11: final 128-bit pair {lo, hi} untorn!");
  CheckEq(sim.RamRead64(kTornCnt), 0ULL, "P0-11: ZERO torn 128-bit reads across all retries");
}

// --- T8 [P0-17]: Cross-Core Zicbom cbo.clean / cbo.flush / cbo.inval ---
void RunT8CrossCoreZicbom(ClusterSim& sim) {
  std::printf("--- [T8 / P0-17] Cross-Core Zicbom cbo.clean / cbo.flush / cbo.inval ---\n");
  std::fill(sim.ram.begin(), sim.ram.end(), 0);
  constexpr uint64_t kCleanPa = 0x80009000ULL;
  constexpr uint64_t kFlushPa = 0x80009040ULL;
  constexpr uint64_t kInvalPa = 0x80009080ULL;
  constexpr uint64_t kSyncPa  = 0x80009100ULL;

  RvBuf b{&sim.ram, kRamBase};
  // Enable Zicbom on both cores: menvcfg = (1<<6) [CBCFE] | (3<<4) [CBIE]
  b.W(RvBuf::Addi(T0, X0, 0x70));
  b.W(RvBuf::Csrrw(X0, kCsrMenvcfg, T0));
  b.W(RvBuf::Csrrs(A0, kCsrMhartid, X0));
  uint64_t br_c1 = b.pc; b.W(RvBuf::Nop());

  // Core 0: wait for sync==1 (Core 1 dirtied kCleanPa & kFlushPa in WB-L1D),
  //         execute cbo.clean(kCleanPa) and cbo.flush(kFlushPa),
  //         then signal mailbox1=1 so TB verifies DRAM immediately has BOTH values
  //         AND overwrites DRAM[kInvalPa] = 0xFEEDFACECAFE0001!
  //         Then wait for sync==2 -> execute cbo.inval(kInvalPa) -> read kInvalPa -> mailbox0!
  b.Li32(S0, static_cast<uint32_t>(kCleanPa));
  b.Li32(S1, static_cast<uint32_t>(kFlushPa));
  b.Li32(S2, static_cast<uint32_t>(kInvalPa));
  b.Li32(S3, static_cast<uint32_t>(kSyncPa));
  b.Li32(S4, 0x10020060U);

  // Pre-cache kInvalPa (=0) in Core 0's L1D & L2
  b.W(RvBuf::Ld(T5, S2, 0));

  uint64_t wt1 = b.pc;
  b.W(RvBuf::Ld(T0, S3, 0));
  b.W(RvBuf::Addi(T1, X0, 1));
  b.W(RvBuf::Bne(T0, T1, static_cast<int32_t>(wt1 - b.pc)));

  b.W(RvBuf::CboClean(S0));
  b.W(RvBuf::CboFlush(S1));
  b.W(RvBuf::Fence());
  b.W(RvBuf::Addi(T2, X0, 1));
  b.W(RvBuf::Sd(T2, S4, 8)); // mailbox1 = 1 (clean & flush done!)

  // Wait for mailbox1 == 2? No, wait for TB to write kSyncPa? Better: TB polls mailbox1==1,
  // checks DRAM, writes DRAM[kInvalPa], and writes Cluster CSR mailbox1 = 2? No, TB can't write
  // CSR directly without JTAG -> use a dedicated uncached? No: wait ~64 cycles or poll mailbox1 via SBA!
  // Even cleaner: Core 0 spins on a loop of 400 NOPs after setting mailbox1=1, and TB writes DRAM[kInvalPa]
  // immediately on the exact cycle mailbox1 transitions 0->1!
  b.W(RvBuf::Addi(T3, X0, 200));
  uint64_t dly = b.pc;
  b.W(RvBuf::Addi(T3, T3, -1));
  b.W(RvBuf::Bne(T3, X0, static_cast<int32_t>(dly - b.pc)));

  b.W(RvBuf::CboInval(S2));
  b.W(RvBuf::Fence());
  b.W(RvBuf::Ld(T6, S2, 0));
  b.W(RvBuf::Sd(T6, S4, 0)); // mailbox0 = newly read DRAM[kInvalPa]!
  b.W(RvBuf::Jal(X0, 0));

  // Core 1: dirty kCleanPa & kFlushPa in Core 1's WB-L1D, then set kSyncPa=1
  uint64_t c1_pc = b.pc;
  b.PatchAt(br_c1, RvBuf::Bne(A0, X0, static_cast<int32_t>(c1_pc - br_c1)));
  b.Li32(S0, static_cast<uint32_t>(kCleanPa));
  b.Li32(S1, static_cast<uint32_t>(kFlushPa));
  b.Li32(S3, static_cast<uint32_t>(kSyncPa));
  b.Li64(T0, T1, 0x1122334455667788ULL);
  b.W(RvBuf::Sd(T0, S0, 0));
  b.Li64(T0, T1, 0x99AABBCCDDEEFF00ULL);
  b.W(RvBuf::Sd(T0, S1, 0));
  b.W(RvBuf::Addi(T2, X0, 1));
  b.W(RvBuf::Sd(T2, S3, 0));
  b.W(RvBuf::Jal(X0, 0));

  sim.Reset(false);
  bool checked_clean_flush = false;
  for (int i = 0; i < 20000 && sim.dut->mailbox0_o == 0; ++i) {
    sim.Tick();
    if (!checked_clean_flush && sim.dut->mailbox1_o == 1ULL) {
      checked_clean_flush = true;
      CheckEq(sim.RamRead64(kCleanPa), 0x1122334455667788ULL,
              "P0-17: cbo.clean on Core 0 drained Core 1 WB-L1D + L2 to DRAM");
      CheckEq(sim.RamRead64(kFlushPa), 0x99AABBCCDDEEFF00ULL,
              "P0-17: cbo.flush on Core 0 flushed Core 1 WB-L1D + L2 to DRAM");
      // Backdoor-update DRAM behind L1D/L2 before Core 0 executes cbo.inval!
      sim.RamWrite64(kInvalPa, 0xFEEDFACECAFE0001ULL);
    }
  }
  if (sim.dut->mailbox0_o == 0) sim.DumpDbg("T8");
  Check(checked_clean_flush, "P0-17: reached clean/flush verification checkpoint");
  CheckEq(sim.dut->mailbox0_o, 0xFEEDFACECAFE0001ULL,
          "P0-17: cbo.inval invalidated L2 + L1D -> Core 0 read fresh DRAM value");
}

// --- T9 [P0-18]: Coherent VirtIO DMA on WB-Cached RAM + Svpbmt NC/IO Bypass ---
void RunT9CoherentVirtioAndSvpbmt(ClusterSim& sim) {
  std::printf("--- [T9 / P0-18] Coherent VirtIO DMA (WB-Cached) + Svpbmt NC/IO L2 Bypass ---\n");
  std::fill(sim.ram.begin(), sim.ram.end(), 0);
  std::fill(sim.disk.begin(), sim.disk.end(), 0);
  // Pre-fill disk sector 0 with known pattern for READ test
  const uint64_t kDiskMagic = 0x56495254494F3030ULL; // "VIRTIO00"
  std::memcpy(&sim.disk[0], &kDiskMagic, 8);

  // Part A: VirtIO-MMIO v2 on normal WB-cached RAM (PBMT=0, cache_en=1, ZERO cbo/evict!)
  constexpr uint64_t kVDesc  = 0x80010000ULL;
  constexpr uint64_t kVAvail = 0x80010400ULL;
  constexpr uint64_t kVUsed  = 0x80010800ULL;
  constexpr uint64_t kVHdr   = 0x80010C00ULL;
  constexpr uint64_t kVWBuf  = 0x80011000ULL;
  constexpr uint64_t kVRBuf  = 0x80011400ULL;
  constexpr uint64_t kVStat  = 0x80011800ULL;
  constexpr uint64_t kWriteMagic = 0xD177C04ED7A01234ULL;

  // Part B: Sv48 S-mode page tables (identity-map 0x8000_0000..0x8003_FFFF)
  //   0x8002_0000: PBMT=0 (PMA)
  //   0x8002_1000: PBMT=1 (NC -> AxCACHE=4'b0010, AxLEN=0, 0 L2 alloc)
  //   0x8002_2000: PBMT=2 (IO -> AxCACHE=4'b0000, AxLEN=0, 0 L2 alloc)
  constexpr uint64_t kPtL3  = 0x80018000ULL;
  constexpr uint64_t kPtL2  = 0x80019000ULL;
  constexpr uint64_t kPtL1  = 0x8001A000ULL;
  constexpr uint64_t kPtL0  = 0x8001B000ULL;
  constexpr uint64_t kPaPma = 0x80020000ULL;
  constexpr uint64_t kPaNc  = 0x80021000ULL;
  constexpr uint64_t kPaIo  = 0x80022000ULL;

  // Build Sv48 identity page tables for 0x8000_0000..0x8003_FFFF (L3[0]->L2[2]->L1[0]->L0[0..63])
  sim.RamWrite64(kPtL3 + 0 * 8, MakePte(kPtL2, kPteV));
  sim.RamWrite64(kPtL2 + 2 * 8, MakePte(kPtL1, kPteV));
  sim.RamWrite64(kPtL1 + 0 * 8, MakePte(kPtL0, kPteV));
  for (uint64_t pg = 0; pg < 64; ++pg) {
    uint64_t pa = kRamBase + (pg << 12);
    uint64_t fl = kPteV | kPteR | kPteW | kPteX | kPteA | kPteD;
    if (pa == kPaNc) fl |= kPtePbmtNc;
    if (pa == kPaIo) fl |= kPtePbmtIo;
    sim.RamWrite64(kPtL0 + pg * 8, MakePte(pa, fl));
  }
  // Map Cluster CSR page 0x1002_0000 (L3[0]->L2[0]->L1[128]->L0[32]) using 1GiB gigapage at L2[0] (IO)!
  sim.RamWrite64(kPtL2 + 0 * 8, MakePte(0x00000000ULL, kPteV | kPteR | kPteW | kPteA | kPteD | kPtePbmtIo));

  RvBuf b{&sim.ram, kRamBase};
  b.W(RvBuf::Csrrs(A0, kCsrMhartid, X0));
  uint64_t br_sec = b.pc; b.W(RvBuf::Nop()); // Core 1 spins cleanly

  // --- Part A: Coherent VirtIO WRITE (sector 1) + READ (sector 0) on WB-cached RAM! ---
  b.Li32(S0, 0x10001000U); // VIRTIO_BASE
  b.W(RvBuf::Sw(X0, S0, 0x070));          // Status = 0 (reset)
  b.W(RvBuf::Addi(T0, X0, 0x03));
  b.W(RvBuf::Sw(T0, S0, 0x070));          // Status = ACKNOWLEDGE | DRIVER
  b.W(RvBuf::Addi(T0, X0, 1));
  b.W(RvBuf::Sw(T0, S0, 0x024));          // DriverFeaturesSel = 1
  b.W(RvBuf::Sw(T0, S0, 0x020));          // DriverFeatures = VERSION_1
  b.W(RvBuf::Addi(T0, X0, 0x0B));
  b.W(RvBuf::Sw(T0, S0, 0x070));          // Status = FEATURES_OK
  b.W(RvBuf::Sw(X0, S0, 0x030));          // QueueSel = 0
  b.W(RvBuf::Addi(T0, X0, 16));
  b.W(RvBuf::Sw(T0, S0, 0x038));          // QueueNum = 16
  b.Li32(T0, static_cast<uint32_t>(kVDesc));  b.W(RvBuf::Sw(T0, S0, 0x080)); b.W(RvBuf::Sw(X0, S0, 0x084));
  b.Li32(T0, static_cast<uint32_t>(kVAvail)); b.W(RvBuf::Sw(T0, S0, 0x090)); b.W(RvBuf::Sw(X0, S0, 0x094));
  b.Li32(T0, static_cast<uint32_t>(kVUsed));  b.W(RvBuf::Sw(T0, S0, 0x0A0)); b.W(RvBuf::Sw(X0, S0, 0x0A4));
  b.W(RvBuf::Addi(T0, X0, 1));
  b.W(RvBuf::Sw(T0, S0, 0x044));          // QueueReady = 1
  b.W(RvBuf::Addi(T0, X0, 0x0F));
  b.W(RvBuf::Sw(T0, S0, 0x070));          // Status = DRIVER_OK

  // Chain 0: WRITE sector 1 with kWriteMagic left DIRTY in Core 0's WB-L1D!
  b.Li32(S1, static_cast<uint32_t>(kVHdr));
  b.W(RvBuf::Addi(T0, X0, 1)); b.W(RvBuf::Sw(T0, S1, 0));  // type=OUT(1)
  b.W(RvBuf::Sw(X0, S1, 4));                               // reserved=0
  b.W(RvBuf::Sd(T0, S1, 8));                               // sector=1
  b.Li32(S2, static_cast<uint32_t>(kVWBuf));
  b.Li64(T1, T2, kWriteMagic);
  b.W(RvBuf::Sd(T1, S2, 0)); // DIRTY in WB-L1D!
  b.Li32(S3, static_cast<uint32_t>(kVStat));
  b.W(RvBuf::Addi(T0, X0, 0xFF)); b.W(RvBuf::Sb(T0, S3, 0)); // Pre-fill 0xFF in WB-L1D!

  b.Li32(S4, static_cast<uint32_t>(kVDesc));
  b.W(RvBuf::Sd(S1, S4, 0)); b.W(RvBuf::Addi(T0, X0, 16)); b.W(RvBuf::Sw(T0, S4, 8));
  b.W(RvBuf::Addi(T0, X0, 1)); b.W(RvBuf::Sh(T0, S4, 12)); b.W(RvBuf::Sh(T0, S4, 14)); // d0: NEXT, next=1
  b.W(RvBuf::Sd(S2, S4, 16)); b.W(RvBuf::Addi(T0, X0, 512)); b.W(RvBuf::Sw(T0, S4, 24));
  b.W(RvBuf::Addi(T0, X0, 1)); b.W(RvBuf::Sh(T0, S4, 28)); b.W(RvBuf::Addi(T0, X0, 2)); b.W(RvBuf::Sh(T0, S4, 30)); // d1
  b.W(RvBuf::Sd(S3, S4, 32)); b.W(RvBuf::Addi(T0, X0, 1)); b.W(RvBuf::Sw(T0, S4, 40));
  b.W(RvBuf::Addi(T0, X0, 2)); b.W(RvBuf::Sh(T0, S4, 44)); b.W(RvBuf::Sh(X0, S4, 46)); // d2: WRITE

  b.Li32(S5, static_cast<uint32_t>(kVAvail));
  b.W(RvBuf::Sh(X0, S5, 0)); b.W(RvBuf::Sh(X0, S5, 4)); // ring[0]=0
  b.W(RvBuf::Addi(T0, X0, 1)); b.W(RvBuf::Sh(T0, S5, 2)); // avail.idx=1 (DIRTY in WB-L1D!)
  // Ring QueueNotify WITHOUT any cbo.clean / l2_evict_line!
  b.W(RvBuf::Sw(X0, S0, 0x050));

  uint64_t wt_v0 = b.pc;
  b.W(RvBuf::Lw(T0, S0, 0x060));
  b.W(RvBuf::Andi(T0, T0, 1));
  b.W(RvBuf::Beq(T0, X0, static_cast<int32_t>(wt_v0 - b.pc)));
  b.W(RvBuf::Sw(T0, S0, 0x064)); // InterruptACK

  // Immediately read status byte (was 0xFF in WB-L1D!) & used.idx (NO l2_evict_line!)
  b.W(RvBuf::Lbu(S6, S3, 0)); // expect 0
  b.Li32(S7, static_cast<uint32_t>(kVUsed));
  b.W(RvBuf::Lhu(S8, S7, 2)); // expect 1

  // Chain 1: READ sector 0 into kVRBuf (pre-cached with stale 0xAA in WB-L1D!)
  b.Li32(S2, static_cast<uint32_t>(kVRBuf));
  b.W(RvBuf::Addi(T0, X0, 0xAA)); b.W(RvBuf::Sd(T0, S2, 0)); // Stale in WB-L1D!
  b.W(RvBuf::Sw(X0, S1, 0));  // type=IN(0)
  b.W(RvBuf::Sd(X0, S1, 8));  // sector=0
  b.W(RvBuf::Addi(T0, X0, 0xFF)); b.W(RvBuf::Sb(T0, S3, 0));
  b.W(RvBuf::Sd(S2, S4, 16)); // d1.addr = kVRBuf
  b.W(RvBuf::Addi(T0, X0, 3)); b.W(RvBuf::Sh(T0, S4, 28)); // NEXT | WRITE
  b.W(RvBuf::Sh(X0, S5, 6));  // avail.ring[1]=0
  b.W(RvBuf::Addi(T0, X0, 2)); b.W(RvBuf::Sh(T0, S5, 2)); // avail.idx=2
  b.W(RvBuf::Sw(X0, S0, 0x050)); // QueueNotify

  uint64_t wt_v1 = b.pc;
  b.W(RvBuf::Lw(T0, S0, 0x060));
  b.W(RvBuf::Andi(T0, T0, 1));
  b.W(RvBuf::Beq(T0, X0, static_cast<int32_t>(wt_v1 - b.pc)));
  b.W(RvBuf::Sw(T0, S0, 0x064));

  b.W(RvBuf::Ld(S9, S2, 0)); // MUST read kDiskMagic (NOT stale 0xAA!)
  // Pack Part A check into mailbox1: (S6==0 && S8==1 && S9==kDiskMagic) -> kDiskMagic!
  b.Li32(T5, 0x10020068U);
  b.W(RvBuf::Bne(S6, X0, 12));
  b.W(RvBuf::Addi(T0, X0, 1));
  b.W(RvBuf::Bne(S8, T0, 8));
  b.W(RvBuf::Sd(S9, T5, 0)); // mailbox1 = kDiskMagic on success!

  // --- Part B: Enter Sv48 S-mode with menvcfg.PBMTE=1 and test PMA / NC / IO ---
  // Configure PMP0 TOR all-access so S-mode has full physical memory access
  b.Li64(T0, T1, 0x3FFFFFFFFFFFFFFFULL);
  b.W(RvBuf::Csrrw(X0, kCsrPmpaddr0, T0));
  b.W(RvBuf::Addi(T0, X0, 0x0F)); // R|W|X|TOR
  b.W(RvBuf::Csrrw(X0, kCsrPmpcfg0, T0));
  // menvcfg.PBMTE = bit 62
  b.W(RvBuf::Addi(T0, X0, 1));
  b.W(RvBuf::Slli(T0, T0, 62));
  b.W(RvBuf::Csrrw(X0, kCsrMenvcfg, T0));
  // satp = Sv48 (mode=9 << 60) | (kPtL3 >> 12)
  b.Li64(T0, T1, (9ULL << 60) | (kPtL3 >> 12));
  b.W(RvBuf::Csrrw(X0, kCsrSatp, T0));
  b.W(RvBuf::SfenceVma());
  // mstatus.MPP = S-mode (01 << 11)
  b.Li32(T0, 0x00000800U);
  b.W(RvBuf::Csrrw(X0, kCsrMstatus, T0));
  uint64_t mepc_patch = b.pc;
  b.W(RvBuf::Nop()); b.W(RvBuf::Nop()); b.W(RvBuf::Nop()); b.W(RvBuf::Nop());
  b.W(RvBuf::Csrrw(X0, kCsrMepc, T0));
  b.W(RvBuf::Mret());

  // S-mode entry:
  uint64_t smode_pc = b.pc;
  {
    uint32_t v = static_cast<uint32_t>(smode_pc);
    uint32_t hi = ((v + 0x800U) >> 12) & 0xFFFFFU;
    int32_t  lo = static_cast<int32_t>(v & 0xFFFU);
    if (lo >= 0x800) lo -= 0x1000;
    b.PatchAt(mepc_patch + 0, RvBuf::Lui(T0, hi));
    b.PatchAt(mepc_patch + 4, RvBuf::Addi(T0, T0, lo));
    b.PatchAt(mepc_patch + 8, RvBuf::Slli(T0, T0, 32));
    b.PatchAt(mepc_patch + 12, RvBuf::Srli(T0, T0, 32));
  }
  // 1. Write & Read NC page (0x8002_1000) -> MUST emit AxCACHE=0010, AxLEN=0
  b.Li32(S0, static_cast<uint32_t>(kPaNc));
  b.Li64(T0, T1, 0x1111222233334444ULL);
  b.W(RvBuf::Sd(T0, S0, 0));
  b.W(RvBuf::Ld(A1, S0, 0));

  // 2. Write & Read IO page (0x8002_2000) -> MUST emit AxCACHE=0000, AxLEN=0
  b.Li32(S1, static_cast<uint32_t>(kPaIo));
  b.Li64(T0, T1, 0x5555666677778888ULL);
  b.W(RvBuf::Sd(T0, S1, 0));
  b.W(RvBuf::Ld(A2, S1, 0));

  // 3. Write & Read PMA page (0x8002_0000) -> MUST emit AxCACHE=1111
  b.Li32(S2, static_cast<uint32_t>(kPaPma));
  b.Li64(T0, T1, 0x9999AAAABBBBCCCCULL);
  b.W(RvBuf::Sd(T0, S2, 0));
  b.W(RvBuf::Ld(A3, S2, 0));

  sim.RamWrite64(kPaNc + 8, 0x1111222233334444ULL);
  sim.RamWrite64(kPaIo + 8, 0x5555666677778888ULL);
  b.W(RvBuf::Lwu(A4, S0, 12));
  b.W(RvBuf::Lbu(A5, S1, 11));
  // Include both narrow loads in the architectural signature.
  b.W(RvBuf::Xor(T2, A1, A2));
  b.W(RvBuf::Xor(T2, T2, A3));
  b.W(RvBuf::Xor(T2, T2, A4));
  b.W(RvBuf::Xor(T2, T2, A5));
  b.Li32(T5, 0x10020060U);
  b.W(RvBuf::Sd(T2, T5, 0));
  b.W(RvBuf::Jal(X0, 0));

  // Core 1 idle loop
  uint64_t sec_pc = b.pc;
  b.PatchAt(br_sec, RvBuf::Bne(A0, X0, static_cast<int32_t>(sec_pc - br_sec)));
  b.W(RvBuf::Jal(X0, 0));

  sim.Reset(false);
  sim.virtio_en = true;
  for (int i = 0; i < 40000 && sim.dut->mailbox0_o == 0; ++i) sim.Tick();
  sim.virtio_en = false;
  if (sim.dut->mailbox0_o == 0) sim.DumpDbg("T9");

  // Verify Part A (Coherent VirtIO DMA on WB-cached memory!)
  CheckEq(sim.v_last_read_payload, kWriteMagic,
          "P0-18a: VirtIO DMA READ observed Core 0 dirty WB-L1D payload (0 SW flush!)");
  uint64_t disk_sec1 = 0;
  std::memcpy(&disk_sec1, &sim.disk[512], 8);
  CheckEq(disk_sec1, kWriteMagic, "P0-18a: VirtIO disk sector 1 persisted exact WB-L1D data");
  CheckEq(sim.dut->mailbox1_o, kDiskMagic,
          "P0-18a: Core 0 observed VirtIO DMA WRITE status=0, used.idx=1, & sector 0 data (0 l2_evict_line!)");

  // Verify Part B (Svpbmt NC/IO L2 bypass & exact AXI4 AxCACHE / AxLEN!)
  const uint64_t kExpXor = 0x1111222233334444ULL ^ 0x5555666677778888ULL ^ 0x9999AAAABBBBCCCCULL ^
                           0x11112222ULL ^ 0x77ULL;
  CheckEq(sim.dut->mailbox0_o, kExpXor, "P0-18b: Svpbmt NC/IO/PMA data round-trip exact");

  bool saw_nc_wr = false, saw_nc_rd = false, saw_io_wr = false, saw_io_rd = false, saw_pma_rd = false;
  for (const auto& t : sim.axi_log) {
    if (t.addr == kPaNc && t.is_wr  && t.cache == 0x2 && t.len == 0) saw_nc_wr = true;
    if (t.addr == kPaNc && !t.is_wr && t.cache == 0x2 && t.len == 0) saw_nc_rd = true;
    if (t.addr == kPaIo && t.is_wr  && t.cache == 0x0 && t.len == 0) saw_io_wr = true;
    if (t.addr == kPaIo && !t.is_wr && t.cache == 0x0 && t.len == 0) saw_io_rd = true;
    if ((t.addr & ~63ULL) == kPaPma && !t.is_wr && t.cache == 0xF)   saw_pma_rd = true;
  }
  auto check_read = [&](const char* name, uint64_t addr, uint8_t size, uint8_t cache) {
    unsigned observed = 0;
    unsigned matching = 0;
    for (const auto& t : sim.axi_log) {
      if (t.is_wr || (t.addr >> 3) != (addr >> 3)) continue;
      ++observed;
      matching += (t.addr == addr && t.size == size && t.len == 0 && t.cache == cache);
      std::printf("%s AR addr=0x%llx size=%u len=%u cache=%u\n", name,
                  static_cast<unsigned long long>(t.addr), t.size, t.len, t.cache);
    }
    Check(observed == 1 && matching == 1, std::string(name) + " exact narrow AXI transfer");
  };
  std::printf("mailbox=0x%016llx expected=0x%016llx\n",
              static_cast<unsigned long long>(sim.dut->mailbox0_o),
              static_cast<unsigned long long>(kExpXor));
  check_read("NC LWU", kPaNc + 12, 2, 2);
  check_read("IO LBU", kPaIo + 11, 0, 0);
  Check(saw_nc_wr && saw_nc_rd, "P0-18b: Svpbmt NC emitted exact AxCACHE=4'b0010, AxLEN=0 (L2 bypassed)");
  Check(saw_io_wr && saw_io_rd, "P0-18b: Svpbmt IO emitted exact AxCACHE=4'b0000, AxLEN=0 (L2 bypassed)");
  Check(saw_pma_rd, "P0-18b: Svpbmt PMA emitted AxCACHE=4'b1111 via L2");
}

// --- T10 [P0-22]: Coherent Debug SBA RAM via Live JTAG->DTM->DM ---
void RunT10CoherentDebugSba(ClusterSim& sim) {
  std::printf("--- [T10 / P0-22] Coherent Debug SBA RAM Read/Write via JTAG TAP ---\n");
  std::fill(sim.ram.begin(), sim.ram.end(), 0);
  constexpr uint64_t kSbaPa   = 0x8000A000ULL;
  constexpr uint64_t kDirtyV  = 0x5BA0D17712345678ULL;
  constexpr uint64_t kNewSbaV = 0x5BA0F2E587654321ULL;

  RvBuf b{&sim.ram, kRamBase};
  b.W(RvBuf::Csrrs(A0, kCsrMhartid, X0));
  uint64_t br_sec = b.pc; b.W(RvBuf::Nop());

  // Core 0: write kDirtyV to kSbaPa (stays dirty in WB-L1D!), signal mailbox1=1,
  //         then poll kSbaPa until it changes from kDirtyV -> write observed new value to mailbox0!
  b.Li32(S0, static_cast<uint32_t>(kSbaPa));
  b.Li64(T0, T1, kDirtyV);
  b.W(RvBuf::Sd(T0, S0, 0));
  b.Li32(S1, 0x10020068U);
  b.W(RvBuf::Addi(T2, X0, 1));
  b.W(RvBuf::Sd(T2, S1, 0)); // mailbox1 = 1

  uint64_t poll_sba = b.pc;
  b.W(RvBuf::Ld(T3, S0, 0));
  b.W(RvBuf::Beq(T3, T0, static_cast<int32_t>(poll_sba - b.pc)));
  b.Li32(S2, 0x10020060U);
  b.W(RvBuf::Sd(T3, S2, 0)); // mailbox0 = new value written by SBA!
  b.W(RvBuf::Jal(X0, 0));

  uint64_t sec_pc = b.pc;
  b.PatchAt(br_sec, RvBuf::Bne(A0, X0, static_cast<int32_t>(sec_pc - br_sec)));
  b.W(RvBuf::Jal(X0, 0));

  sim.Reset(false);
  for (int i = 0; i < 4000 && sim.dut->mailbox1_o == 0; ++i) sim.Tick();
  CheckEq(sim.dut->mailbox1_o, 1ULL, "P0-22: Core 0 dirtied kSbaPa in WB-L1D");
  CheckEq(sim.RamRead64(kSbaPa), 0ULL, "P0-22: backing DRAM still 0 prior to coherent SBA read");

  sim.JtagInitDmi();
  uint64_t sba_got = sim.SbaRead64(kSbaPa);
  CheckEq(sba_got, kDirtyV,
          "P0-22: JTAG SBA READ drained Core 0 dirty WB-L1D + L2 and read exact kDirtyV!");

  sim.SbaWrite64(kSbaPa, kNewSbaV);
  for (int i = 0; i < 6000 && sim.dut->mailbox0_o == 0; ++i) sim.Tick();
  CheckEq(sim.dut->mailbox0_o, kNewSbaV,
          "P0-22: JTAG SBA WRITE invalidated L1D + L2 -> Core 0 immediately observed kNewSbaV!");
}

// --- T11 [P1-1, P1-3, P2-1]: External Multi-Cluster Snoop + Sentinel Tag/PRCT Parity ---
void RunT11ExtSnoopAndSentinelParity(ClusterSim& sim) {
  std::printf("--- [T11 / P1-1, P1-3, P2-1] External Multi-Cluster Snoop & Sentinel Tag/PRCT Parity ---\n");
  std::fill(sim.ram.begin(), sim.ram.end(), 0);
  constexpr uint64_t kExtPa   = 0x8000B000ULL;
  constexpr uint64_t kDirtyE  = 0xE7759009ABCDEF01ULL;
  constexpr uint64_t kRemoteE = 0xE775900999998888ULL;

  RvBuf b{&sim.ram, kRamBase};
  b.W(RvBuf::Csrrs(A0, kCsrMhartid, X0));
  uint64_t br_sec = b.pc; b.W(RvBuf::Nop());

  // Core 0: write kDirtyE to kExtPa (WB-L1D dirty), set mailbox1=1,
  //         then poll kExtPa until external cluster updates it -> report in mailbox0!
  b.Li32(S0, static_cast<uint32_t>(kExtPa));
  b.Li64(T0, T1, kDirtyE);
  b.W(RvBuf::Sd(T0, S0, 0));
  b.Li32(S1, 0x10020068U);
  b.W(RvBuf::Addi(T2, X0, 1));
  b.W(RvBuf::Sd(T2, S1, 0));

  uint64_t poll_e = b.pc;
  b.W(RvBuf::Ld(T3, S0, 0));
  b.W(RvBuf::Beq(T3, T0, static_cast<int32_t>(poll_e - b.pc)));
  b.Li32(S2, 0x10020060U);
  b.W(RvBuf::Sd(T3, S2, 0));
  b.W(RvBuf::Jal(X0, 0));

  uint64_t sec_pc = b.pc;
  b.PatchAt(br_sec, RvBuf::Bne(A0, X0, static_cast<int32_t>(sec_pc - br_sec)));
  b.W(RvBuf::Jal(X0, 0));

  sim.Reset(false);
  for (int i = 0; i < 4000 && sim.dut->mailbox1_o == 0; ++i) sim.Tick();
  CheckEq(sim.RamRead64(kExtPa), 0ULL, "P1-1: DRAM still 0 prior to ext_snoop_inv_valid_i");

  // Pulse external multi-cluster snoop port for 1 cycle!
  sim.dut->ext_snoop_inv_valid_i = 1;
  sim.dut->ext_snoop_inv_all_i   = 0;
  sim.dut->ext_snoop_inv_pa_i    = kExtPa;
  sim.Tick();
  sim.dut->ext_snoop_inv_valid_i = 0;

  bool saw_busy_hi = false, saw_busy_lo = false;
  for (int i = 0; i < 500; ++i) {
    if (sim.dut->ext_snoop_busy_o) saw_busy_hi = true;
    else if (saw_busy_hi) { saw_busy_lo = true; break; }
    sim.Tick();
  }
  Check(saw_busy_hi && saw_busy_lo, "P1-1: ext_snoop_busy_o cleanly toggled 0->1->0");
  CheckEq(sim.RamRead64(kExtPa), kDirtyE,
          "P1-1: external multi-cluster snoop flushed Core 0 dirty WB-L1D to DRAM!");

  // Remote cluster now updates DRAM behind L2 -> Core 0 MUST observe kRemoteE!
  sim.RamWrite64(kExtPa, kRemoteE);
  for (int i = 0; i < 6000 && sim.dut->mailbox0_o == 0; ++i) sim.Tick();
  CheckEq(sim.dut->mailbox0_o, kRemoteE,
          "P1-1: external snoop invalidated L2 + L1D -> Core 0 fetched remote update!");

  // --- P2-1(a): Real L2 Tag Parity Error -> mosaic_coh_sentinel cause_mask[4] + bus_clamp ---
  // Inject parity error during fresh Bank 0 boot refills so real tag_par_q gets corrupted
  // on tag_we_c and detected on the next ST_TAG_DIR lookup!
  sim.Reset(false);
  sim.dut->l2_bank_par_inj_err_i = 0x1U; // Bank 0 tag parity inject
  bool tag_tripped = false;
  for (int i = 0; i < 600; ++i) {
    sim.Tick();
    if (sim.dut->l2_bank_tag_par_err_obs_o & 1U) {
      sim.dut->l2_bank_par_inj_err_i = 0;
    }
    if (sim.dut->sentinel_fault_o && ((sim.dut->sentinel_cause_mask_o >> 4) & 1U) &&
        sim.dut->cluster_bus_clamp_o) {
      tag_tripped = true;
      break;
    }
  }
  sim.dut->l2_bank_par_inj_err_i = 0;
  Check(tag_tripped,
        "P2-1a: real L2 Tag parity fault tripped sentinel_cause_mask[4] & cluster_bus_clamp_o=1");

  // --- P2-1(b): Real L2 PRCT Parity Error -> mosaic_coh_sentinel cause_mask[5] + bus_clamp ---
  sim.Reset(false);
  sim.dut->l2_bank_par_inj_err_i = 0x2U; // Bank 0 PRCT parity inject
  bool prct_tripped = false;
  for (int i = 0; i < 600; ++i) {
    sim.Tick();
    if (sim.dut->l2_bank_prct_par_err_obs_o & 1U) {
      sim.dut->l2_bank_par_inj_err_i = 0;
    }
    if (sim.dut->sentinel_fault_o && ((sim.dut->sentinel_cause_mask_o >> 5) & 1U) &&
        sim.dut->cluster_bus_clamp_o) {
      prct_tripped = true;
      break;
    }
  }
  sim.dut->l2_bank_par_inj_err_i = 0;
  Check(prct_tripped,
        "P2-1b: real L2 PRCT parity fault tripped sentinel_cause_mask[5] & cluster_bus_clamp_o=1");
}

#ifdef W26_NC_AUDIT
#include "w26_nc_io.hpp"
#endif
#endif // TB_MODE_CLUSTER_2C

#ifdef TB_MODE_CLUSTER_6C_POD

// --- T12 [P0-9 & P0-12]: Live 6-Core 3-Pod (`POD_MODE_EN=1`) WB-L1D Coherence + Scoped Rebind ---
void RunT12Pod6CCoherenceAndScopedRebind(ClusterSim& sim) {
  std::printf("--- [T12 / P0-9 & P0-12] Live 6C/4B 3-Pod (POD_MODE_EN=1) WB-L1D Coherence ---\n");
  std::fill(sim.ram.begin(), sim.ram.end(), 0);
  // 6-core relay chain across ALL 3 pods (intra-pod + cross-pod WB-L1D dirty passing!):
  //   Core 0 (Pod 0) writes slot[0]=0x1001 -> Core 1 (Pod 0, INTRA-POD!) reads slot[0], writes slot[1]=slot[0]+0x100
  //   Core 2 (Pod 1, CROSS-POD!) reads slot[1], writes slot[2]=slot[1]+0x100
  //   Core 3 (Pod 1, INTRA-POD!) reads slot[2], writes slot[3]=slot[2]+0x100
  //   Core 4 (Pod 2, CROSS-POD!) reads slot[3], writes slot[4]=slot[3]+0x100
  //   Core 5 (Pod 2, INTRA-POD!) reads slot[4], writes slot[5]=slot[4]+0x100
  //   PLUS all 6 cores run 10x amoadd.d on shared counter -> exact sum = 60!
  //   PLUS Core 2 (Pod 1) maintains private page 0x8003_0000 while Pod 0 toggles pod_fuse_req_i!
  constexpr uint64_t kSlotBase = 0x80005000ULL; // 64B-spaced slots: +0x00, +0x40, ... +0x140
  constexpr uint64_t kAmoSum   = 0x80005400ULL;
  constexpr uint64_t kIdTicket = 0x80005440ULL; // Unique cluster-wide hart ID 0..5 across all 3 pods
  constexpr uint64_t kPod1Priv = 0x80030000ULL;

  RvBuf b{&sim.ram, kRamBase};
  // Each w4_pod_top assigns local mhartid 0/1 inside its pod; claim unique cluster ID 0..5 via amoadd.d!
  b.Li32(S6, static_cast<uint32_t>(kIdTicket));
  b.W(RvBuf::Addi(T1, X0, 1));
  b.W(RvBuf::AmoAddD(A0, S6, T1)); // a0 = unique cluster-wide ID (0..5)

  // Every core does 10x amoadd.d (+1) to kAmoSum
  b.Li32(S0, static_cast<uint32_t>(kAmoSum));
  b.W(RvBuf::Addi(T0, X0, 10));
  uint64_t amo_lp = b.pc;
  b.W(RvBuf::AmoAddD(X0, S0, T1));
  b.W(RvBuf::Addi(T0, T0, -1));
  b.W(RvBuf::Bne(T0, X0, static_cast<int32_t>(amo_lp - b.pc)));

  // Core with unique ID 2 establishes its Pod 1 private page value 0xC02E22225555AAAA!
  b.W(RvBuf::Addi(T2, X0, 2));
  uint64_t skip_c2 = b.pc; b.W(RvBuf::Nop());
  b.Li32(S5, static_cast<uint32_t>(kPod1Priv));
  b.Li64(T3, T4, 0xC02E22225555AAAAULL);
  b.W(RvBuf::Sd(T3, S5, 0));
  b.PatchAt(skip_c2, RvBuf::Bne(A0, T2, static_cast<int32_t>(b.pc - skip_c2)));

  // Relay chain: slot address = kSlotBase + (id << 6)
  b.Li32(S1, static_cast<uint32_t>(kSlotBase));
  b.W(RvBuf::Slli(T2, A0, 6));
  b.W(RvBuf::Add(S2, S1, T2)); // my_slot

  uint64_t br_nonzero = b.pc; b.W(RvBuf::Nop());
  // ID 0: start chain with 0x1001 in WB-L1D!
  b.Li32(T3, 0x1001U);
  b.W(RvBuf::Sd(T3, S2, 0));
  uint64_t j_done = b.pc; b.W(RvBuf::Nop());

  // IDs 1..5: poll prev_slot = my_slot - 64 until != 0, then write prev + 0x100 to my_slot!
  uint64_t nz_pc = b.pc;
  b.PatchAt(br_nonzero, RvBuf::Bne(A0, X0, static_cast<int32_t>(nz_pc - br_nonzero)));
  b.W(RvBuf::Addi(S3, S2, -64)); // prev_slot
  uint64_t wt_prev = b.pc;
  b.W(RvBuf::Ld(T3, S3, 0));
  b.W(RvBuf::Beq(T3, X0, static_cast<int32_t>(wt_prev - b.pc)));
  b.W(RvBuf::Addi(T3, T3, 0x100));
  b.W(RvBuf::Sd(T3, S2, 0));

  uint64_t after_relay = b.pc;
  b.PatchAt(j_done, RvBuf::Jal(X0, static_cast<int32_t>(after_relay - j_done)));

  // ID 5 waits until kAmoSum == 60, then writes mailbox1 (60) and mailbox0 (0x1501)!
  b.W(RvBuf::Addi(T4, X0, 5));
  uint64_t br_not5 = b.pc; b.W(RvBuf::Nop());
  b.W(RvBuf::Addi(T5, X0, 60));
  uint64_t wt_sum = b.pc;
  b.W(RvBuf::Ld(T6, S0, 0));
  b.W(RvBuf::Bne(T6, T5, static_cast<int32_t>(wt_sum - b.pc)));
  b.Li32(S4, 0x10020060U);
  b.W(RvBuf::Sd(T6, S4, 8)); // mailbox1 = final amo sum (60!) (written BEFORE mailbox0!)
  b.W(RvBuf::Sd(T3, S4, 0)); // mailbox0 = final relay value (0x1501!)
  uint64_t idle_pc = b.pc;
  b.PatchAt(br_not5, RvBuf::Bne(A0, T4, static_cast<int32_t>(idle_pc - br_not5)));
  b.W(RvBuf::Jal(X0, 0));

  sim.Reset(false);
  // Run full 6-core 3-Pod WB-L1D relay + 60x amoadd.d!
  for (int i = 0; i < 60000 && sim.dut->mailbox0_o == 0; ++i) {
    sim.Tick();
  }
  if (sim.dut->mailbox0_o != 0x1501ULL) {
    sim.DumpDbg("T12_PRE");
    std::printf("  [DBG T12] ret2=%u ret3=%u ret4=%u ret5=%u ticket=%llu sum=%llu\n",
                ClusterSim::FlatU32(sim.dut->core_commit_ctr_flat_o, 2),
                ClusterSim::FlatU32(sim.dut->core_commit_ctr_flat_o, 3),
                ClusterSim::FlatU32(sim.dut->core_commit_ctr_flat_o, 4),
                ClusterSim::FlatU32(sim.dut->core_commit_ctr_flat_o, 5),
                static_cast<unsigned long long>(sim.RamRead64(kIdTicket)),
                static_cast<unsigned long long>(sim.RamRead64(kAmoSum)));
  }
  CheckEq(sim.dut->mailbox0_o, 0x1501ULL,
          "P0-9: 6C 3-Pod (POD_MODE_EN=1) intra-pod & cross-pod WB-L1D relay 0x1001->0x1501!");
  CheckEq(sim.dut->mailbox1_o, 60ULL,
          "P0-9: 6C 3-Pod (POD_MODE_EN=1) 6-core atomic amoadd.d sum == 60");

  // Exercise live Pod 0 fusion -> split transition (triggers P0-12 scoped pod_mode_rebind on Pod 0!)
  sim.dut->pod_fuse_req_i  = 0x1U; // Pod 0 requests fusion
  sim.dut->pod_split_req_i = 0x0U;
  for (int i = 0; i < 400; ++i) sim.Tick();
  sim.dut->pod_fuse_req_i  = 0x0U;
  sim.dut->pod_split_req_i = 0x1U; // Pod 0 requests return to split
  for (int i = 0; i < 400; ++i) sim.Tick();
  sim.dut->pod_split_req_i = 0x0U;

  // Trigger external snoop to flush Pod 1's private page to DRAM & verify intact!
  sim.dut->ext_snoop_inv_valid_i = 1;
  sim.dut->ext_snoop_inv_all_i   = 0;
  sim.dut->ext_snoop_inv_pa_i    = kPod1Priv;
  sim.Tick();
  sim.dut->ext_snoop_inv_valid_i = 0;
  for (int i = 0; i < 400; ++i) sim.Tick();
  CheckEq(sim.RamRead64(kPod1Priv), 0xC02E22225555AAAAULL,
          "P0-12: Pod 1 (Core 2) private page 100% intact across Pod 0 fusion/split rebind!");
  CheckEq(sim.dut->sentinel_fault_o, 0ULL,
          "P0-9/P0-12: Coh-Sentinel zero faults across 6C 3-Pod relay & Pod 0 fusion/split");
}

#endif // TB_MODE_CLUSTER_6C_POD

#endif // TB_MODE_UNIT

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::printf("==========================================================================\n");
#ifdef TB_MODE_UNIT
  std::printf(" MosaicRV Track R12 Directed Closure Suite [UNIT: Bridge + L2 Dir]\n");
  std::printf("==========================================================================\n");
  RunT1BridgeBProbeDirtyDrain();
  RunT2T3DirScopedRebindAndSidebandCollision();
#elif defined(TB_MODE_CLUSTER_2C)
  std::printf(" MosaicRV Track R12 Directed Closure Suite [LIVE 2C/2B w4_cluster_top]\n");
  std::printf("==========================================================================\n");
  ClusterSim sim;
  if (argc == 2 && std::string(argv[1]) == "--pbmt-width") {
    RunT9CoherentVirtioAndSvpbmt(sim);
    std::printf("T9 %d passed, %d failed\n", g_pass, g_fail);
    return g_fail ? 1 : 0;
  }
#ifdef W26_NC_AUDIT
  if (argc == 2) return RunNcAudit(sim, argv[1]);
#endif
  RunT4ImemDirtyConflict(sim);
  RunT5WbOnlyAndRedirty(sim);
  RunT6WatchdogSafety(sim);
  RunT7AmocasQAtomicity(sim);
  RunT8CrossCoreZicbom(sim);
  RunT9CoherentVirtioAndSvpbmt(sim);
  RunT10CoherentDebugSba(sim);
  RunT11ExtSnoopAndSentinelParity(sim);
#elif defined(TB_MODE_CLUSTER_6C_POD)
  std::printf(" MosaicRV Track R12 Directed Closure Suite [LIVE 6C/4B 3-Pod POD_MODE_EN=1]\n");
  std::printf("==========================================================================\n");
  ClusterSim sim;
  RunT12Pod6CCoherenceAndScopedRebind(sim);
#endif
  std::printf("==========================================================================\n");
  std::printf(" RESULT: %d/%d checks PASSED (%d FAILED)\n", g_pass, g_pass + g_fail, g_fail);
  std::printf("==========================================================================\n");
  return (g_fail == 0) ? 0 : 1;
}
