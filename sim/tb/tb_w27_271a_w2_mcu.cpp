// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w27_271a_w2_mcu.cpp -- Wave 27 Phase 27.1A [P0-W2-01] Verification Suite
//
// Verifies BOTH `W2_CHIMERA_MCU` (DEC_W=2) and legacy `p2` (DEC_W=1) builds of
// `w2_chimera_mcu_top` across:
//   1. `w2_geom_match_o` contract (1 when DEC_W>=2, 0 when DEC_W==1)
//   2. Cold + hot 2-uop op 0x55 @ PC=0x1000 -> RVFI x1=1 (2x) and x2=2 (2x)
//   3. Same-rd RAW 2-uop op 0x56 @ PC=0x1004 (addi x5,x0,10; addi x5,x5,7)
//      cold + hot commit sequence equivalence ([x5=10, x5=17] x2)
//   4. 0-uop fold op 0x57 @ PC=0x1008 -> 1-cycle ack, 0 RVFI commits, next 2-uop intact
//   5. Backpressure stall during 2-uop burst (long-latency DMEM load fills queue,
//      forcing chimera_inj_ready_o backpressure!) -> zero drop, zero duplicate
//   6. 2nd-uop exception (op 0x58 @ PC=0x1020: addi x3,x0,0x33; illegal 0xFFFFFFFF)
//      -> x3=0x33 retires, trap_valid_o=1, trap_cause_o=2, trap_epc_o=0x1020
//   7. 1st-uop exception / flush suppression (op 0x59 @ PC=0x1030: illegal; addi x4,x0,0x44)
//      -> trap_cause_o=2 @ 0x1030, x4 NEVER written; plus chim_cstack_flush_i clears pending uop1
// ============================================================================

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <map>
#include <string>
#include <vector>

#include "verilated.h"
#include "Vw2_chimera_mcu_top.h"

#ifndef EXPECT_DEC_W
#define EXPECT_DEC_W 2
#endif

static int g_pass = 0;
static int g_fail = 0;
#define CHECK(cond, msg)                                                 \
  do {                                                                   \
    if (cond) {                                                          \
      ++g_pass;                                                          \
      std::printf("  [PASS] %s\n", msg);                                 \
    } else {                                                             \
      ++g_fail;                                                          \
      std::printf("  [FAIL] %s\n", msg);                                 \
    }                                                                    \
  } while (0)

static uint32_t crc32c_byte(uint32_t crc, uint8_t data) {
  crc ^= uint32_t(data);
  for (int b = 0; b < 8; ++b) {
    crc = (crc & 1U) ? ((crc >> 1) ^ 0x82F63B78U) : (crc >> 1);
  }
  return crc;
}

static uint32_t crc32c_cfg_word(uint32_t crc, uint8_t op, uint8_t idx, uint64_t data) {
  crc = crc32c_byte(crc, op & 3U);
  crc = crc32c_byte(crc, idx);
  for (int i = 0; i < 8; ++i) {
    crc = crc32c_byte(crc, uint8_t((data >> (i * 8)) & 0xFFU));
  }
  return crc;
}

static uint32_t enc_i(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return ((uint32_t(imm) & 0xFFFU) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
}

static uint32_t enc_u(uint32_t imm20, uint32_t rd, uint32_t op) {
  return (imm20 << 12) | (rd << 7) | op;
}

static uint64_t make_lut(bool valid, uint8_t cs_op, uint8_t glen, uint8_t ucnt, uint8_t tpl_base) {
  uint64_t v = 0;
  v |= valid ? 1ULL : 0ULL;
  v |= uint64_t(cs_op & 7U) << 1;
  v |= uint64_t(glen & 0xFU) << 4;
  v |= uint64_t(ucnt & 3U) << 8;
  v |= uint64_t(tpl_base) << 10;
  return v;
}

static uint64_t make_tpl(uint32_t base_insn) {
  return uint64_t(base_insn);
}

struct RvfiEv {
  uint64_t cyc;
  uint64_t pc;
  uint32_t insn;
  uint8_t  rd;
  bool     rd_we;
  uint64_t wdata;
};

struct TrapEv {
  uint64_t cyc;
  uint64_t cause;
  uint64_t epc;
};

struct W2TestHarness {
  struct DmRsp { uint64_t rdata; uint64_t ready_cyc; };
  Vw2_chimera_mcu_top dut;
  std::map<uint64_t, uint64_t> ram;
  std::deque<DmRsp> dm_q;
  std::vector<RvfiEv> rvfi;
  std::vector<TrapEv> traps;
  uint64_t cyc = 0;
  uint64_t dmem_lat = 1;
  bool     dmem_stall = false;

  void step() {
    dut.clk_i = 0;
    dut.imem_req_ready_i = 0; // Hold native fetch idle in Chimera guest test harness
    dut.imem_rsp_valid_i = 0;
    dut.imem_rsp_rdata_i = 0;
    dut.imem_rsp_fault_i = 0;
    dut.imem_rsp_id_i = 0;
    dut.imem_rsp_epoch_i = 0;
    dut.imem_rsp_len_i = 4;

    dut.dmem_req_ready_i = (!dmem_stall && dm_q.size() < 8U) ? 1 : 0;
    if (!dm_q.empty() && cyc >= dm_q.front().ready_cyc) {
      dut.dmem_rsp_valid_i = 1;
      dut.dmem_rsp_rdata_i = dm_q.front().rdata;
      dut.dmem_rsp_fault_i = 0;
    } else {
      dut.dmem_rsp_valid_i = 0;
      dut.dmem_rsp_rdata_i = 0;
      dut.dmem_rsp_fault_i = 0;
    }
    dut.eval();

    bool dm_req = (dut.dmem_req_valid_o && dut.dmem_req_ready_i);
    bool dm_we  = (dut.dmem_req_we_o != 0);
    uint64_t dm_a = dut.dmem_req_addr_o & ~7ULL;
    uint64_t dm_w = dut.dmem_req_wdata_o;
    bool dm_rsp = (dut.dmem_rsp_valid_i && dut.dmem_rsp_ready_o);

    dut.clk_i = 1;
    dut.eval();

    if (dut.rst_ni && !dut.rst_sync_o) {
      for (int lane = 0; lane < 2; ++lane) {
        if (!((dut.rvfi_valid_o >> lane) & 1U)) continue;
        RvfiEv e{};
        e.cyc   = cyc;
        e.pc    = uint64_t(dut.rvfi_pc_o[2 * lane]) |
                  (uint64_t(dut.rvfi_pc_o[2 * lane + 1]) << 32);
        e.insn  = uint32_t((dut.rvfi_insn_o >> (lane * 32)) & 0xFFFFFFFFULL);
        e.rd_we = ((dut.rvfi_rd_we_o >> lane) & 1U) != 0;
        e.rd    = (dut.rvfi_rd_addr_o >> (lane * 5)) & 0x1FU;
        e.wdata = uint64_t(dut.rvfi_rd_wdata_o[2 * lane]) |
                  (uint64_t(dut.rvfi_rd_wdata_o[2 * lane + 1]) << 32);
        rvfi.push_back(e);
      }
      if (dut.trap_valid_o) {
        traps.push_back({cyc, dut.trap_cause_o, dut.trap_epc_o});
      }
    }
    ++cyc;

    if (dm_rsp && !dm_q.empty()) dm_q.pop_front();
    if (dm_req) {
      if (dm_we) {
        ram[dm_a] = dm_w;
        dm_q.push_back({0ULL, cyc + dmem_lat});
      } else {
        uint64_t val = ram.count(dm_a) ? ram[dm_a] : 0xCAFEBABE00000001ULL;
        dm_q.push_back({val, cyc + dmem_lat});
      }
    }
  }

  void reset() {
    dut.rst_ni = 1; dut.clk_i = 0; dut.eval();
    dut.rst_ni = 0; dut.clk_i = 0; dut.dft_scan_en_i = 0;
    dut.cache_en_i = 0; dut.fab_dyn_i = 0; dut.fab_sched_mode_i = 0;
    dut.fe_bpu_en_i = 1; dut.fe_fast_fetch_en_i = 1;
    dut.irq_msip_i = 0; dut.irq_mtip_i = 0; dut.irq_meip_i = 0; dut.irq_seip_i = 0;
    dut.mtime_i = 0;
    dut.chim_mode_key_i = 1; dut.chim_hw_caps_i = 0xFF; dut.chim_cfg_lock_i = 0;
    dut.chim_cfg_valid_i = 0; dut.chim_xcmd_valid_i = 0; dut.chim_guest_valid_i = 0;
    dut.chim_branch_cond_i = 0; dut.chim_cstack_flush_i = 0; dut.chim_linmem_chk_v_i = 0;
    dm_q.clear();
    rvfi.clear();
    traps.clear();
    dmem_lat = 1;
    dmem_stall = false;
    for (int i = 0; i < 6; ++i) step();
    dut.rst_ni = 1;
    for (int i = 0; i < 4; ++i) step();
  }

  void send_xcmd(uint8_t op, uint64_t arg = 0) {
    dut.chim_xcmd_valid_i = 1; dut.chim_xcmd_op_i = op; dut.chim_xcmd_arg_i = arg;
    step();
    dut.chim_xcmd_valid_i = 0; dut.eval();
  }

  void send_cfg(uint8_t op, uint8_t idx, uint64_t data) {
    dut.chim_cfg_valid_i = 1; dut.chim_cfg_op_i = op; dut.chim_cfg_idx_i = idx; dut.chim_cfg_data_i = data;
    step();
    dut.chim_cfg_valid_i = 0; dut.eval();
  }

  bool load_test_pack() {
    send_xcmd(7, 1); // BEGIN_LOAD
    if (!dut.chim_xcmd_ok_o) return false;
    uint32_t crc = 0xFFFFFFFFU;
    uint32_t nwr = 0;
    auto put_cfg = [&](uint8_t op, uint8_t idx, uint64_t data) {
      send_cfg(op, idx, data);
      crc = crc32c_cfg_word(crc, op, idx, data);
      ++nwr;
    };

    // op 0x55: 2-uop (addi x1,x0,1 ; addi x2,x0,2)
    put_cfg(0, 0x55, make_lut(true, 0, 1, 2, 0));
    put_cfg(1, 0, make_tpl(enc_i(1, 0, 0, 1, 0x13)));
    put_cfg(1, 1, make_tpl(enc_i(2, 0, 0, 2, 0x13)));

    // op 0x56: 2-uop same-rd RAW (addi x5,x0,10 ; addi x5,x5,7 -> 10 then 17)
    put_cfg(0, 0x56, make_lut(true, 0, 1, 2, 2));
    put_cfg(1, 2, make_tpl(enc_i(10, 0, 0, 5, 0x13)));
    put_cfg(1, 3, make_tpl(enc_i(7,  5, 0, 5, 0x13)));

    // op 0x57: 0-uop fold (pure guest NOP)
    put_cfg(0, 0x57, make_lut(true, 0, 1, 0, 0));

    // op 0x58: 2nd-uop exception (addi x3,x0,0x33 ; illegal 0xFFFFFFFF)
    put_cfg(0, 0x58, make_lut(true, 0, 1, 2, 4));
    put_cfg(1, 4, make_tpl(enc_i(0x33, 0, 0, 3, 0x13)));
    put_cfg(1, 5, make_tpl(0xFFFFFFFFU));

    // op 0x59: 1st-uop exception (illegal 0xFFFFFFFF ; addi x4,x0,0x44)
    put_cfg(0, 0x59, make_lut(true, 0, 1, 2, 6));
    put_cfg(1, 6, make_tpl(0xFFFFFFFFU));
    put_cfg(1, 7, make_tpl(enc_i(0x44, 0, 0, 4, 0x13)));

    // op 0x5A: 2-uop DMEM load + ALU (ld x6, 0(x10) ; addi x7, x7, 1) for backpressure burst
    put_cfg(0, 0x5A, make_lut(true, 0, 1, 2, 8));
    put_cfg(1, 8, make_tpl(enc_i(0, 10, 3, 6, 0x03)));  // ld x6, 0(x10)
    put_cfg(1, 9, make_tpl(enc_i(1, 7,  0, 7, 0x13)));  // addi x7, x7, 1

    // op 0x5B: set base address x10 = 0x00010000 (lui x10, 0x10; positive in RV64) + x7 = 0
    put_cfg(0, 0x5B, make_lut(true, 0, 1, 2, 10));
    put_cfg(1, 10, make_tpl(enc_u(0x00010, 10, 0x37)));
    put_cfg(1, 11, make_tpl(enc_i(0, 0, 0, 7, 0x13)));

    // op 0x5C: 2-uop for flush test (addi x8,x0,0x88 ; addi x9,x0,0x99)
    put_cfg(0, 0x5C, make_lut(true, 0, 1, 2, 12));
    put_cfg(1, 12, make_tpl(enc_i(0x88, 0, 0, 8, 0x13)));
    put_cfg(1, 13, make_tpl(enc_i(0x99, 0, 0, 9, 0x13)));

    // Manifest
    send_cfg(2, 0, (0x01ULL << 32) | 0x43484D33ULL);
    send_cfg(3, 0, (uint64_t(nwr) << 32) | uint64_t(~crc));
    send_xcmd(2, 0); // VALIDATE
    if (!dut.chim_xcmd_ok_o) return false;
    send_xcmd(3, 0); // ACTIVATE
    for (int t = 0; t < 40 && !dut.chim_active_o; ++t) step();
    return dut.chim_active_o != 0;
  }

  bool issue_guest(uint64_t pc, uint8_t op, int drain_cycs = 40) {
    int wait = 0;
    while (!dut.chim_guest_ready_o && wait < 500) {
      step();
      ++wait;
    }
    if (!dut.chim_guest_ready_o) return false;
    dut.chim_guest_valid_i = 1;
    dut.chim_guest_pc_i    = pc;
    dut.chim_guest_bytes_i = op;
    step();
    dut.chim_guest_valid_i = 0;
    for (int t = 0; t < drain_cycs; ++t) step();
    return true;
  }
};

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::printf("=== tb_w27_271a_w2_mcu (EXPECT_DEC_W=%d) ===\n", EXPECT_DEC_W);

  W2TestHarness h;
  h.reset();

  // 1. Geometry contract check
  const int exp_geom = (EXPECT_DEC_W >= 2) ? 1 : 0;
  CHECK(int(h.dut.w2_geom_match_o) == exp_geom,
        EXPECT_DEC_W >= 2 ? "w2_geom_match_o == 1 for DEC_W>=2 (W2_CHIMERA_MCU)"
                          : "w2_geom_match_o == 0 for DEC_W==1 (catches undersized p2 decode_width!)");

  CHECK(h.load_test_pack(), "Signed Chimera-Nano multi-op test pack loaded & activated");

  // 2. Cold + hot 2-uop op 0x55 @ PC=0x1000
  const size_t base0 = h.rvfi.size();
  const uint32_t hits0 = h.dut.chim_pmu_uoc_hits_o;
  CHECK(h.issue_guest(0x1000ULL, 0x55, 30), "Issued cold 2-uop op 0x55 @ 0x1000");
  const size_t mid0 = h.rvfi.size();
  CHECK(h.issue_guest(0x1000ULL, 0x55, 30), "Issued hot 2-uop op 0x55 @ 0x1000");
  const size_t end0 = h.rvfi.size();
  unsigned x1_cnt = 0, x2_cnt = 0;
  for (size_t i = base0; i < end0; ++i) {
    if (h.rvfi[i].pc == 0x1000ULL && h.rvfi[i].rd_we && h.rvfi[i].rd == 1 && h.rvfi[i].wdata == 1ULL) ++x1_cnt;
    if (h.rvfi[i].pc == 0x1000ULL && h.rvfi[i].rd_we && h.rvfi[i].rd == 2 && h.rvfi[i].wdata == 2ULL) ++x2_cnt;
  }
  bool cold_hot_55_eq = (mid0 - base0 == 2) && (end0 - mid0 == 2) &&
                        (h.rvfi[base0].rd == h.rvfi[mid0].rd) && (h.rvfi[base0].wdata == h.rvfi[mid0].wdata) &&
                        (h.rvfi[base0 + 1].rd == h.rvfi[mid0 + 1].rd) && (h.rvfi[base0 + 1].wdata == h.rvfi[mid0 + 1].wdata);
  CHECK(x1_cnt == 2 && x2_cnt == 2 && (h.dut.chim_pmu_uoc_hits_o == hits0 + 1) && cold_hot_55_eq,
        "op 0x55 cold+hot: x1=1 (2x), x2=2 (2x), UOC hit=1, bit-exact cold==hot commit sequence");

  // 3. Same-rd RAW 2-uop op 0x56 @ PC=0x1004 (x5=10 then x5=17) cold + hot
  const size_t base1 = h.rvfi.size();
  CHECK(h.issue_guest(0x1004ULL, 0x56, 30), "Issued cold same-rd RAW op 0x56 @ 0x1004");
  const size_t mid1 = h.rvfi.size();
  CHECK(h.issue_guest(0x1004ULL, 0x56, 30), "Issued hot same-rd RAW op 0x56 @ 0x1004");
  const size_t end1 = h.rvfi.size();
  bool raw_ok = (mid1 - base1 == 2) && (end1 - mid1 == 2) &&
                h.rvfi[base1].rd == 5 && h.rvfi[base1].wdata == 10ULL &&
                h.rvfi[base1 + 1].rd == 5 && h.rvfi[base1 + 1].wdata == 17ULL &&
                h.rvfi[mid1].rd == 5 && h.rvfi[mid1].wdata == 10ULL &&
                h.rvfi[mid1 + 1].rd == 5 && h.rvfi[mid1 + 1].wdata == 17ULL;
  CHECK(raw_ok, "Same-rd RAW op 0x56 cold+hot retires exact sequence [x5=10, x5=17] x2");

  // 4. 0-uop fold op 0x57 @ PC=0x1008 followed immediately by 2-uop op 0x55 @ PC=0x1000
  const size_t base2 = h.rvfi.size();
  CHECK(h.issue_guest(0x1008ULL, 0x57, 16), "Issued 0-uop fold op 0x57 @ 0x1008");
  const size_t mid2 = h.rvfi.size();
  CHECK(h.issue_guest(0x1000ULL, 0x55, 30), "Issued 2-uop op 0x55 immediately after 0-uop fold");
  const size_t end2 = h.rvfi.size();
  CHECK((mid2 == base2) && (end2 - mid2 == 2) &&
        h.rvfi[mid2].rd == 1 && h.rvfi[mid2].wdata == 1ULL &&
        h.rvfi[mid2 + 1].rd == 2 && h.rvfi[mid2 + 1].wdata == 2ULL,
        "0-uop fold produces 0 commits & preserves subsequent 2-uop delivery");

  // 5. Backpressure stall burst: issue 16 back-to-back 2-uop (LD + ADDI x7,x7,1) under stalled DMEM!
  CHECK(h.issue_guest(0x1010ULL, 0x5B, 30), "Initialized base addr x10=0x00010000 and x7=0");
  h.ram[0x00010000ULL] = 0x123456789ABCDEF0ULL;
  const size_t base3 = h.rvfi.size();
  h.dmem_stall = true;
  h.dmem_lat   = 12;
  constexpr int kBurstOps = 16;
  int issued = 0;
  int stall_cycs = 0;
  for (int cyc_i = 0; cyc_i < 2000 && issued < kBurstOps; ++cyc_i) {
    if (cyc_i == 120) h.dmem_stall = false; // Release DMEM after filling LQ/ROB/decode-buf!
    if (h.dut.chim_guest_ready_o) {
      h.dut.chim_guest_valid_i = 1;
      h.dut.chim_guest_pc_i    = 0x1014ULL; // Repeat PC hits UOC at full rate!
      h.dut.chim_guest_bytes_i = 0x5A;
      h.step();
      h.dut.chim_guest_valid_i = 0;
      ++issued;
    } else {
      ++stall_cycs;
      h.step();
    }
  }
  h.dmem_stall = false;
  for (int t = 0; t < 400; ++t) h.step();
  unsigned ld_cnt = 0, add_cnt = 0;
  uint64_t last_x7 = 0;
  bool seq_monotone = true;
  for (size_t i = base3; i < h.rvfi.size(); ++i) {
    if (h.rvfi[i].pc == 0x1014ULL && h.rvfi[i].rd_we && h.rvfi[i].rd == 6 &&
        h.rvfi[i].wdata == 0x123456789ABCDEF0ULL) {
      ++ld_cnt;
    }
    if (h.rvfi[i].pc == 0x1014ULL && h.rvfi[i].rd_we && h.rvfi[i].rd == 7) {
      ++add_cnt;
      if (h.rvfi[i].wdata != last_x7 + 1) seq_monotone = false;
      last_x7 = h.rvfi[i].wdata;
    }
  }
  std::printf("  [INFO] Backpressure burst: issued=%d stall_cycs=%d ld_cnt=%u add_cnt=%u last_x7=%llu\n",
              issued, stall_cycs, ld_cnt, add_cnt, (unsigned long long)last_x7);
  CHECK(issued == kBurstOps && ld_cnt == kBurstOps && add_cnt == kBurstOps &&
        last_x7 == kBurstOps && seq_monotone,
        "Backpressure stall burst: 16/16 2-uop ops retired exact (0 drops, 0 duplicates)");

  // 6. 2nd-uop exception: fresh reset -> op 0x58 @ PC=0x1020 (addi x3,x0,0x33 ; illegal)
  h.reset();
  CHECK(h.load_test_pack(), "Reloaded pack cleanly for 2nd-uop exception test");
  const size_t base4 = h.rvfi.size();
  const size_t tbase4 = h.traps.size();
  CHECK(h.issue_guest(0x1020ULL, 0x58, 40), "Issued 2nd-uop exception op 0x58 @ 0x1020");
  unsigned x3_cnt = 0;
  for (size_t i = base4; i < h.rvfi.size(); ++i) {
    if (h.rvfi[i].pc == 0x1020ULL && h.rvfi[i].rd_we && h.rvfi[i].rd == 3 && h.rvfi[i].wdata == 0x33ULL) ++x3_cnt;
  }
  bool trap2_ok = (h.traps.size() == tbase4 + 1) &&
                  (h.traps[tbase4].cause == 2ULL) &&
                  (h.traps[tbase4].epc == 0x1020ULL);
  CHECK(x3_cnt == 1 && trap2_ok,
        "2nd-uop exception: uop0 (x3=0x33) retires once, uop1 traps cause=2 @ epc=0x1020");

  // 7. 1st-uop exception & flush: fresh reset -> op 0x59 @ PC=0x1030 (illegal ; addi x4,x0,0x44)
  h.reset();
  CHECK(h.load_test_pack(), "Reloaded pack cleanly for 1st-uop exception & flush test");
  const size_t base5 = h.rvfi.size();
  const size_t tbase5 = h.traps.size();
  CHECK(h.issue_guest(0x1030ULL, 0x59, 40), "Issued 1st-uop exception op 0x59 @ 0x1030");
  unsigned x4_cnt = 0;
  for (size_t i = base5; i < h.rvfi.size(); ++i) {
    if (h.rvfi[i].rd_we && h.rvfi[i].rd == 4) ++x4_cnt;
  }
  bool trap1_ok = (h.traps.size() == tbase5 + 1) &&
                  (h.traps[tbase5].cause == 2ULL) &&
                  (h.traps[tbase5].epc == 0x1030ULL);
  CHECK(x4_cnt == 0 && trap1_ok,
        "1st-uop exception: trap cause=2 @ epc=0x1030 and younger uop1 (x4) NEVER commits");

  // 8. Explicit chim_cstack_flush_i during 2-uop Beat-1 (op 0x5C @ PC=0x1040)
  h.reset();
  CHECK(h.load_test_pack(), "Reloaded pack cleanly for explicit flush test");
  const size_t base6 = h.rvfi.size();
  // Issue op 0x5C (cold miss: IDLE -> LUT_RD -> TPL0_RD -> TPL1_RD -> EMIT = 4 cycles to EMIT)
  while (!h.dut.chim_guest_ready_o) h.step();
  h.dut.chim_guest_valid_i = 1;
  h.dut.chim_guest_pc_i    = 0x1040ULL;
  h.dut.chim_guest_bytes_i = 0x5C;
  h.step();
  h.dut.chim_guest_valid_i = 0;
  // Advance 4 cycles to Beat-0 emit, then assert chim_cstack_flush_i on Beat-1!
  h.step(); // LUT_RD
  h.step(); // TPL0_RD
  h.step(); // TPL1_RD
  h.step(); // FSM_EMIT Beat-0 fires uop0 (and in DEC_W=1 latches pend_uop1_v_q)
  if (EXPECT_DEC_W == 1) {
    h.dut.chim_cstack_flush_i = 1;
    h.step(); // Beat-1 suppressed by flush!
    h.dut.chim_cstack_flush_i = 0;
    for (int t = 0; t < 30; ++t) h.step();
    unsigned x8_cnt = 0, x9_cnt = 0;
    for (size_t i = base6; i < h.rvfi.size(); ++i) {
      if (h.rvfi[i].pc == 0x1040ULL && h.rvfi[i].rd_we && h.rvfi[i].rd == 8 && h.rvfi[i].wdata == 0x88ULL) ++x8_cnt;
      if (h.rvfi[i].pc == 0x1040ULL && h.rvfi[i].rd_we && h.rvfi[i].rd == 9 && h.rvfi[i].wdata == 0x99ULL) ++x9_cnt;
    }
    CHECK(x8_cnt == 1 && x9_cnt == 0 && h.dut.chim_guest_ready_o == 1,
          "DEC_W=1 Beat-1 chim_cstack_flush_i suppresses uop1 (x9=0), no duplicate x8, nano returns IDLE");
  } else {
    for (int t = 0; t < 30; ++t) h.step();
    unsigned x8_cnt = 0, x9_cnt = 0;
    for (size_t i = base6; i < h.rvfi.size(); ++i) {
      if (h.rvfi[i].pc == 0x1040ULL && h.rvfi[i].rd_we && h.rvfi[i].rd == 8 && h.rvfi[i].wdata == 0x88ULL) ++x8_cnt;
      if (h.rvfi[i].pc == 0x1040ULL && h.rvfi[i].rd_we && h.rvfi[i].rd == 9 && h.rvfi[i].wdata == 0x99ULL) ++x9_cnt;
    }
    CHECK(x8_cnt == 1 && x9_cnt == 1 && h.dut.chim_guest_ready_o == 1,
          "DEC_W=2 single-beat 2-uop op 0x5C retires both x8=0x88 and x9=0x99 cleanly");
  }

  // Subsequent 2-uop op after flush must still work cleanly
  const size_t base7 = h.rvfi.size();
  CHECK(h.issue_guest(0x1050ULL, 0x55, 30), "Issued post-flush 2-uop op 0x55 @ 0x1050");
  unsigned post_x1 = 0, post_x2 = 0;
  for (size_t i = base7; i < h.rvfi.size(); ++i) {
    if (h.rvfi[i].pc == 0x1050ULL && h.rvfi[i].rd_we && h.rvfi[i].rd == 1 && h.rvfi[i].wdata == 1ULL) ++post_x1;
    if (h.rvfi[i].pc == 0x1050ULL && h.rvfi[i].rd_we && h.rvfi[i].rd == 2 && h.rvfi[i].wdata == 2ULL) ++post_x2;
  }
  CHECK(post_x1 == 1 && post_x2 == 1, "Post-flush 2-uop op retires x1=1 & x2=2 cleanly");

  std::printf("RESULT (EXPECT_DEC_W=%d): %d passed, %d failed\n", EXPECT_DEC_W, g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
