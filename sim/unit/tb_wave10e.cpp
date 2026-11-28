// ============================================================================
// tb_wave10e.cpp -- CASE=fusion.wide_coherence_spec (Wave 10E)
//
// Verifies Wave 10E Wide Core Fusion (2xW8 = 16-wide HPC), Wide Adaptive SMT
// (16-lane broker + personality controller + 8-bit ROB / 9-bit PRF borrow),
// Wide 64-entry Distributed ROB, and live WB-L1D + Tile-L0 cross-core snoop
// coherence on `mosaic_fused_dualcore`:
//   1. `mosaic_core_fusion #(.BASE_WIDTH(8))`: independent width 8 -> fused
//      width 16, 20-uop obligation drain at 16 uops/cycle.
//      Kills MOSAIC_FUSION_MUTANT_WIDTH_CLAMP_4.
//   2. `mosaic_distributed_rob #(.SEG_ENTRIES(16))`: 24 live entries across
//      4 segments completed out-of-order and retired strictly oldest-first.
//      Kills MOSAIC_DROB_MUTANT_IDX_TRUNC.
//   3. `mosaic_lane_broker #(.LANES_MAX(16))` & `mosaic_personality_ctrl`
//      `#(.LANES_MAX(16))` & `mosaic_hart_borrow #(.ROB_IDX_W(8), .PRD_W(9))`:
//      5-bit quota 16/12/8/4 (no 4-bit wrap to 0) + high-bit rob/prd tags.
//      Kills MOSAIC_LANE_MUTANT_QUOTA_4BIT_WRAP.
//   4. Live `mosaic_fused_dualcore` with WB-L1D (`cache_en_i=1`) + Tile-L0
//      (`unconv_mpp_en_i=1`): Core 1's pure WB-L1D store hit (zero bus write!)
//      immediately invalidates Core 0's Tile-L0 entry AND breaks Core 0's
//      LR/SC reservation (`sc.d` fails) and after Core 1 flushes dirty lines
//      Core 0 reads the updated value rather than stale L1D/Tile-L0 data.
//      Kills MOSAIC_FUS_MUTANT_NO_WB_L1D_SNOOP.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <deque>
#include <map>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vmosaic_wave10e_tb.h"

#include "memory_model.h"
#include "mosaic_platform.h"
#include "sim_common.h"

using mosaic::AccessStatus;
using mosaic::MemoryModel;
using mosaic::Options;
using mosaic::Reporter;

namespace {

constexpr uint64_t kRamBase = MOSAIC_RAM_BASE;
constexpr uint64_t kEntryOff = 0x1200;
constexpr uint64_t kLineA = kRamBase + 0x20100;
constexpr uint64_t kLineB = kRamBase + 0x20140;
constexpr uint64_t kOutSc = kRamBase + 0x20200;
constexpr uint64_t kOutVal = kRamBase + 0x20208;
constexpr uint64_t kOldVal = 0x1111222233334444ULL;
constexpr uint64_t kNewVal = 0xDEADBEEFCAFEBABEULL;

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw std::runtime_error(where + ": " + detail);
}

class Asm10E {
 public:
  explicit Asm10E(uint64_t base) : base_(base) {}
  uint64_t CurPc() const { return base_ + uint64_t(bytes_.size()); }

  void PadTo(uint64_t off) {
    // Jump from reset vector (offset 0) directly to entry offset so TOHOST/signature stay untouched
    if (bytes_.empty() && off > 4) {
      const int32_t imm = int32_t(off);
      const uint32_t j = (uint32_t((imm >> 20) & 1) << 31) |
                         (uint32_t((imm >> 1) & 0x3ff) << 21) |
                         (uint32_t((imm >> 11) & 1) << 20) |
                         (uint32_t((imm >> 12) & 0xff) << 12) | 0x6fu;
      Emit32(j);
    }
    while (bytes_.size() < off) Emit32(0u);
  }
  void Addi(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 0, rd, 0x13)); }
  void Lui(int rd, uint32_t imm20) { Emit32(((imm20 & 0xfffffu) << 12) | ((rd & 0x1f) << 7) | 0x37u); }
  void Auipc(int rd, uint32_t imm20) { Emit32(((imm20 & 0xfffffu) << 12) | ((rd & 0x1f) << 7) | 0x17u); }
  void Slli(int rd, int rs1, int sh) { Emit32(EncI(sh & 0x3f, rs1, 1, rd, 0x13)); }
  void Ori(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 6, rd, 0x13)); }
  void Ld(int rd, int rs1, int imm) { Emit32(EncI(imm, rs1, 3, rd, 0x03)); }
  void Sd(int rs2, int rs1, int imm) { Emit32(EncS(imm, rs2, rs1, 3, 0x23)); }
  void LrD(int rd, int rs1) {
    // funct5=00010, aq=0, rl=0, rs2=0, funct3=011, opcode=0101111
    Emit32((0x02u << 27) | ((rs1 & 0x1fu) << 15) | (3u << 12) | ((rd & 0x1fu) << 7) | 0x2fu);
  }
  void ScD(int rd, int rs2, int rs1) {
    // funct5=00011, aq=0, rl=0, funct3=011, opcode=0101111
    Emit32((0x03u << 27) | ((rs2 & 0x1fu) << 20) | ((rs1 & 0x1fu) << 15) | (3u << 12) | ((rd & 0x1fu) << 7) | 0x2fu);
  }
  void Fence() { Emit32(0x0ff0000fu); }
  void FenceI() { Emit32(0x0000100fu); }
  void JalSelf() { Emit32(0x0000006fu); }

  void LaAbs(int rd, uint64_t target) {
    const int64_t delta = int64_t(target) - int64_t(CurPc());
    const uint32_t lo_u = uint32_t(delta) & 0xfffu;
    const uint32_t hi = uint32_t((delta + 0x800) >> 12) & 0xfffffu;
    const int lo = int(lo_u) - ((lo_u & 0x800u) ? 0x1000 : 0);
    Auipc(rd, hi);
    Addi(rd, rd, lo);
  }

  void Li64(int rd, uint64_t val) {
    // Load 64-bit constant cleanly via 11-bit chunks
    Addi(rd, 0, int((val >> 55) & 0x1ffu));
    for (int shift = 44; shift >= 0; shift -= 11) {
      Slli(rd, rd, 11);
      Ori(rd, rd, int((val >> shift) & 0x7ffu));
    }
  }

  void EmitExit(uint64_t tohost_addr) {
    Fence();
    FenceI();
    Addi(5, 0, 1);
    LaAbs(6, tohost_addr);
    Sd(5, 6, 0);
    Fence();
    FenceI();
    JalSelf();
  }

  const std::vector<uint8_t>& Bytes() const { return bytes_; }

 private:
  static uint32_t EncI(int imm, int rs1, int f3, int rd, int op) {
    return ((uint32_t(imm) & 0xfffu) << 20) | ((uint32_t(rs1) & 0x1fu) << 15) |
           ((uint32_t(f3) & 0x7u) << 12) | ((uint32_t(rd) & 0x1fu) << 7) | (uint32_t(op) & 0x7fu);
  }
  static uint32_t EncS(int imm, int rs2, int rs1, int f3, int op) {
    const uint32_t u = uint32_t(imm) & 0xfffu;
    return ((u >> 5) << 25) | ((uint32_t(rs2) & 0x1fu) << 20) | ((uint32_t(rs1) & 0x1fu) << 15) |
           ((uint32_t(f3) & 0x7u) << 12) | ((u & 0x1fu) << 7) | (uint32_t(op) & 0x7fu);
  }
  void Emit32(uint32_t w) {
    bytes_.push_back(uint8_t(w & 0xffu));
    bytes_.push_back(uint8_t((w >> 8) & 0xffu));
    bytes_.push_back(uint8_t((w >> 16) & 0xffu));
    bytes_.push_back(uint8_t((w >> 24) & 0xffu));
  }
  uint64_t base_;
  std::vector<uint8_t> bytes_;
};

struct PendingImem {
  uint64_t ready_cycle = 0;
  uint64_t data = 0;
  bool fault = false;
  uint32_t id = 0;
  uint32_t epoch = 0;
  uint8_t len = 4;
};

struct PendingDmem {
  uint64_t ready_cycle = 0;
  uint64_t data = 0;
  bool fault = false;
};

void Step(Vmosaic_wave10e_tb& dut, uint64_t& cyc) {
  dut.clk = 0;
  dut.eval();
  dut.clk = 1;
  dut.eval();
  ++cyc;
}

void ZeroInputs(Vmosaic_wave10e_tb& dut) {
  dut.fus_fuse_req_i = 0;
  dut.fus_split_req_i = 0;
  dut.fus_sw_coop_ack_i = 0;
  dut.fus_h0_busy_i = 0;
  dut.fus_h1_busy_i = 0;
  dut.fus_pending_oblig_i = 0;
  dut.fus_h0_pc_i = 0;
  dut.fus_h1_pc_i = 0;
  dut.fus_h0_asid_i = 0;
  dut.fus_h1_asid_i = 0;
  dut.fus_step_valid_i = 0;
  dut.fus_step_uops_i = 0;
  dut.fus_step_remote_i = 0;
  dut.fus_fault_irq_i = 0;

  dut.drob_alloc_valid_i = 0;
  dut.drob_alloc_seg_i = 0;
  dut.drob_alloc_pc_i = 0;
  dut.drob_alloc_rd_i = 0;
  dut.drob_comp_valid_i = 0;
  dut.drob_comp_seq_i = 0;
  dut.drob_comp_val_i = 0;
  dut.drob_comp_fault_i = 0;
  dut.drob_comp_cause_i = 0;

  dut.lane_req_valid_i = 0;
  dut.lane_req_quota_i = 0;
  dut.lane_ack_i = 0;

  dut.pers_explicit_mode_i = 0;

  dut.bor_target_mode_i = 0;
  dut.bor_h0_req_valid_i = 0;
  dut.bor_h0_prefer_borrowed_i = 0;
  dut.bor_h0_op_i = 0;
  dut.bor_h0_rs1_i = 0;
  dut.bor_h0_rs2_i = 0;
  dut.bor_h0_rob_idx_i = 0;
  dut.bor_h0_prd_i = 0;

  dut.dual_core_en_i = 0;
  dut.dual_cache_en_i = 1;
  dut.dual_unconv_mpp_en_i = 1;

  dut.c0_imem_req_ready_i = 1;
  dut.c0_imem_rsp_valid_i = 0;
  dut.c0_imem_rsp_rdata_i = 0;
  dut.c0_imem_rsp_fault_i = 0;
  dut.c0_imem_rsp_id_i = 0;
  dut.c0_imem_rsp_epoch_i = 0;
  dut.c0_imem_rsp_len_i = 4;

  dut.c0_dmem_req_ready_i = 1;
  dut.c0_dmem_rsp_valid_i = 0;
  dut.c0_dmem_rsp_rdata_i = 0;
  dut.c0_dmem_rsp_fault_i = 0;

  dut.c1_imem_req_ready_i = 1;
  dut.c1_imem_rsp_valid_i = 0;
  dut.c1_imem_rsp_rdata_i = 0;
  dut.c1_imem_rsp_fault_i = 0;
  dut.c1_imem_rsp_id_i = 0;
  dut.c1_imem_rsp_epoch_i = 0;
  dut.c1_imem_rsp_len_i = 4;

  dut.c1_dmem_req_ready_i = 1;
  dut.c1_dmem_rsp_valid_i = 0;
  dut.c1_dmem_rsp_rdata_i = 0;
  dut.c1_dmem_rsp_fault_i = 0;
}

void RunWideUnitChecks(Vmosaic_wave10e_tb& dut, uint64_t& cyc) {
  // 1. Wide 2xW8 Core Fusion (effective_width 8 -> 16, 20-uop obligation drain)
  if (dut.fus_eff_width_o != 8) {
    Fail("wide_fusion", "expected independent width 8, got " + std::to_string(int(dut.fus_eff_width_o)));
  }
  dut.fus_fuse_req_i = 1;
  dut.fus_sw_coop_ack_i = 1;
  dut.fus_h0_pc_i = 0x80001000ULL;
  dut.fus_h1_pc_i = 0x80002000ULL;
  dut.fus_h0_asid_i = 0x12;
  dut.fus_h1_asid_i = 0x12;
  dut.fus_pending_oblig_i = 20;
  int drain_cycles = 0;
  for (int i = 0; i < 40 && !dut.fus_active_o; ++i) {
    Step(dut, cyc);
    ++drain_cycles;
  }
  if (!dut.fus_active_o || dut.fus_eff_width_o != 16 || drain_cycles < 20) {
    Fail("wide_fusion", "expected fused active with effective_width=16 after >=20 obligation drain cycles, got active=" +
                            std::to_string(int(dut.fus_active_o)) + " width=" +
                            std::to_string(int(dut.fus_eff_width_o)) + " drain=" +
                            std::to_string(drain_cycles));
  }
  dut.fus_fuse_req_i = 0;
  // Retire 16 uops in one fused cycle (tests 5-bit step_uops_i and 8-bit obligations)
  dut.fus_step_valid_i = 1;
  dut.fus_step_uops_i = 16;
  dut.fus_step_remote_i = 1;
  Step(dut, cyc);
  if (dut.fus_retired_ops_o != 16 || dut.fus_h0_saved_pc_o != 0x80001040ULL) {
    Fail("wide_fusion", "after 16-wide step expected retired=16 pc=0x80001040, got retired=" +
                            std::to_string(int(dut.fus_retired_ops_o)) + " pc=" +
                            mosaic::Hex(dut.fus_h0_saved_pc_o));
  }
  dut.fus_step_uops_i = 4;
  Step(dut, cyc);
  dut.fus_step_valid_i = 0;
  if (dut.fus_retired_ops_o != 20 || dut.fus_h0_saved_pc_o != 0x80001050ULL) {
    Fail("wide_fusion", "after 2nd step expected retired=20 pc=0x80001050");
  }
  // Split back cleanly
  dut.fus_pending_oblig_i = 4;
  dut.fus_split_req_i = 1;
  for (int i = 0; i < 24 && dut.fus_state_o != 0; ++i) Step(dut, cyc);
  dut.fus_split_req_i = 0;
  if (dut.fus_state_o != 0 || dut.fus_eff_width_o != 8) {
    Fail("wide_fusion", "split did not restore FS_INDEPENDENT width=8");
  }

  // 2. Wide 64-entry Distributed ROB (24 simultaneous live entries > 16)
  constexpr int kN = 24;
  std::vector<uint8_t> seqs;
  for (int i = 0; i < kN; ++i) {
    if (!dut.drob_alloc_ready_o) Fail("wide_drob", "alloc_ready unexpectedly low at i=" + std::to_string(i));
    dut.drob_alloc_valid_i = 1;
    dut.drob_alloc_seg_i = uint8_t(i & 3);
    dut.drob_alloc_pc_i = 0x10000ULL + uint64_t(i) * 4ULL;
    dut.drob_alloc_rd_i = uint8_t((i % 30) + 1);
    dut.eval();
    seqs.push_back(dut.drob_alloc_seq_o);
    Step(dut, cyc);
  }
  dut.drob_alloc_valid_i = 0;
  if (dut.drob_live_count_o != kN) {
    Fail("wide_drob", "expected live_count=" + std::to_string(kN) + ", got " +
                          std::to_string(int(dut.drob_live_count_o)));
  }
  // Complete youngest-first (23 down to 1) -> must NOT retire until seq 0 completes
  for (int i = kN - 1; i >= 1; --i) {
    dut.drob_comp_valid_i = 1;
    dut.drob_comp_seq_i = seqs[i];
    dut.drob_comp_val_i = 0xA0000ULL + uint64_t(i);
    Step(dut, cyc);
    if (dut.drob_retire_valid_o) Fail("wide_drob", "premature retirement before head seq 0 completed");
  }
  // Now complete seq 0 and verify strict oldest-first retirement 0..23
  dut.drob_comp_valid_i = 1;
  dut.drob_comp_seq_i = seqs[0];
  dut.drob_comp_val_i = 0xA0000ULL;
  Step(dut, cyc);
  dut.drob_comp_valid_i = 0;

  for (int i = 0; i < kN; ++i) {
    if (!dut.drob_retire_valid_o) {
      Fail("wide_drob", "expected retire_valid at i=" + std::to_string(i) +
                            " live=" + std::to_string(int(dut.drob_live_count_o)));
    }
    const uint64_t exp_pc = 0x10000ULL + uint64_t(i) * 4ULL;
    const uint64_t exp_val = 0xA0000ULL + uint64_t(i);
    if (dut.drob_retire_seq_o != seqs[i] || dut.drob_retire_pc_o != exp_pc ||
        dut.drob_retire_val_o != exp_val || dut.drob_retire_seg_o != uint8_t(i & 3)) {
      Fail("wide_drob", "retire mismatch at i=" + std::to_string(i) +
                            " got seq=" + std::to_string(int(dut.drob_retire_seq_o)) +
                            " pc=" + std::to_string(dut.drob_retire_pc_o) +
                            " val=" + std::to_string(dut.drob_retire_val_o));
    }
    Step(dut, cyc);
  }
  if (dut.drob_live_count_o != 0) Fail("wide_drob", "DROB not empty after draining 24 entries");

  // 3. 16-lane Broker (5-bit quota, no 4-bit wrap to 0)
  if (dut.lane_quota_o != 16 || dut.lane_quota_max_o != 16 || dut.lane_quota_reset_o != 16) {
    Fail("lane_16", "expected 16/16/16 out of reset, got " +
                        std::to_string(int(dut.lane_quota_o)) + "/" +
                        std::to_string(int(dut.lane_quota_max_o)) + "/" +
                        std::to_string(int(dut.lane_quota_reset_o)));
  }
  auto resize_to = [&](uint8_t q) {
    dut.lane_req_valid_i = 1;
    dut.lane_req_quota_i = q;
    dut.lane_ack_i = 1;
    for (int t = 0; t < 20 && dut.lane_quota_o != q; ++t) Step(dut, cyc);
    dut.lane_req_valid_i = 0;
    dut.lane_ack_i = 0;
    if (dut.lane_quota_o != q) {
      Fail("lane_16", "failed to publish quota=" + std::to_string(int(q)) +
                          ", got " + std::to_string(int(dut.lane_quota_o)));
    }
  };
  resize_to(12);
  resize_to(8);
  resize_to(16);
  if (dut.lane_publish_ctr_o < 3) Fail("lane_16", "expected >=3 lane publishes");

  // 4. 16-lane Personality Controller
  if (dut.pers_quota_h0_o != 16 || dut.pers_quota_h1_o != 0) {
    Fail("pers_16", "PERS_SCALAR expected 16/0, got " +
                        std::to_string(int(dut.pers_quota_h0_o)) + "/" +
                        std::to_string(int(dut.pers_quota_h1_o)));
  }
  auto switch_pers = [&](uint8_t mode, uint8_t exp_h0, uint8_t exp_h1) {
    dut.pers_explicit_mode_i = mode;
    for (int t = 0; t < 20 && dut.pers_active_mode_o != mode; ++t) Step(dut, cyc);
    if (dut.pers_active_mode_o != mode || dut.pers_quota_h0_o != exp_h0 ||
        dut.pers_quota_h1_o != exp_h1) {
      Fail("pers_16", "mode " + std::to_string(int(mode)) + " expected " +
                          std::to_string(int(exp_h0)) + "/" + std::to_string(int(exp_h1)) +
                          " got " + std::to_string(int(dut.pers_quota_h0_o)) + "/" +
                          std::to_string(int(dut.pers_quota_h1_o)));
    }
  };
  switch_pers(1, 8, 8);   // PERS_SMT
  switch_pers(2, 12, 4);  // PERS_BORROW
  switch_pers(3, 16, 0);  // PERS_RVV

  // 5. Wide Hart Borrow (ROB_IDX_W=8, PRD_W=9)
  dut.bor_target_mode_i = 2;  // MODE_BORROW
  for (int t = 0; t < 12 && dut.bor_active_mode_o != 2; ++t) Step(dut, cyc);
  if (dut.bor_active_mode_o != 2) Fail("borrow_w8", "failed to enter MODE_BORROW");
  dut.bor_h0_req_valid_i = 1;
  dut.bor_h0_prefer_borrowed_i = 1;
  dut.bor_h0_op_i = 0;  // ADD
  dut.bor_h0_rs1_i = 0x1000ULL;
  dut.bor_h0_rs2_i = 0x0234ULL;
  dut.bor_h0_rob_idx_i = 0xE5;   // > 6-bit (63)
  dut.bor_h0_prd_i = 0x1A3;      // > 7-bit (127)
  bool saw_wb = false;
  for (int t = 0; t < 12; ++t) {
    Step(dut, cyc);
    dut.bor_h0_req_valid_i = 0;
    if (dut.bor_h0_wb_valid_o) {
      if (!dut.bor_h0_wb_from_borrowed_o || dut.bor_h0_wb_rob_idx_o != 0xE5 ||
          dut.bor_h0_wb_prd_o != 0x1A3 || dut.bor_h0_wb_data_o != 0x1234ULL) {
        Fail("borrow_w8", "high-bit tag/data corruption on borrowed WB");
      }
      saw_wb = true;
      break;
    }
  }
  if (!saw_wb) Fail("borrow_w8", "did not observe borrowed WB");
}

void RunLiveWbL1dCoherenceCheck(Vmosaic_wave10e_tb& dut, uint64_t& cyc) {
  // Separate instruction RAMs + unified shared data RAM (models coherent dual-core memory)
  MemoryModel imem0, imem1, shared_dmem;

  auto write_u64 = [&](MemoryModel& m, uint64_t addr, uint64_t val) {
    if (m.Write(addr, 8, val) != AccessStatus::kOk) Fail("init_ram", "write failed");
  };
  auto read_u64 = [&](MemoryModel& m, uint64_t addr) -> uint64_t {
    uint64_t v = 0;
    if (m.Read(addr, 8, &v) != AccessStatus::kOk) Fail("read_ram", "read failed");
    return v;
  };
  auto load_bytes = [&](MemoryModel& m, uint64_t base, const std::vector<uint8_t>& bytes) {
    for (size_t i = 0; i < bytes.size(); ++i) {
      if (m.Write(base + i, 1, bytes[i]) != AccessStatus::kOk) Fail("load_imem", "write failed");
    }
  };
  write_u64(shared_dmem, kLineA, kOldVal);
  write_u64(shared_dmem, kLineB, kOldVal);
  write_u64(shared_dmem, kOutSc, 0x5555555555555555ULL);
  write_u64(shared_dmem, kOutVal, 0x5555555555555555ULL);

  // Core 0 program:
  //   1. Load Line A twice (fills L1D + Tile-L0, gets Tile-L0 hit)
  //   2. lr.d x10, (Line B)  (establishes reservation on Line B)
  //   3. [TB pauses Core 0 here while Core 1 does WB-L1D store hits on Line A & B + fence.i]
  //   4. sc.d x11, x12, (Line B) (MUST fail: x11 != 0 because Core 1's WB-L1D store hit snooped!)
  //   5. Load Line A -> x13 (MUST observe kNewVal because Tile-L0 + L1D were snooped!)
  //   6. Store x11 -> kOutSc, x13 -> kOutVal, fence.i, exit via TOHOST
  Asm10E p0(kRamBase);
  p0.PadTo(kEntryOff);
  p0.LaAbs(1, kLineA);
  p0.LaAbs(2, kLineB);
  p0.Ld(8, 1, 0);        // miss -> fills L1D + Tile-L0
  for (int i = 0; i < 6; ++i) p0.Addi(0, 0, 0);
  p0.Ld(9, 1, 0);        // Tile-L0 hit!
  p0.Ld(9, 1, 0);        // Tile-L0 hit!
  p0.LrD(10, 2);         // establish LR/SC reservation on Line B
  // Cushion > ROB(64)+IDEC(32) so sc.d is NOT allocated into Core 0's ROB before Phase 2 hold
  for (int i = 0; i < 110; ++i) p0.Addi(0, 0, 0);
  p0.Addi(12, 0, 77);
  p0.ScD(11, 12, 2);     // MUST fail (x11 != 0)
  p0.Ld(13, 1, 0);       // MUST read kNewVal
  p0.LaAbs(3, kOutSc);
  p0.Sd(11, 3, 0);
  p0.LaAbs(4, kOutVal);
  p0.Sd(13, 4, 0);
  p0.EmitExit(MOSAIC_TOHOST);

  // Core 1 program:
  //   1. Warm Line A and Line B in Core 1's WB-L1D via loads (zero bus writes)
  //   2. Store kNewVal to Line A and Line B (WB-L1D STORE HITS! Zero bus writes!)
  //   3. Delay cushion (~48 NOPs) so TB observes Core 0 invalidation BEFORE fence.i!
  //   4. fence.i (flushes dirty WB-L1D lines back to shared RAM) + exit via TOHOST
  Asm10E p1(kRamBase);
  p1.PadTo(kEntryOff);
  p1.LaAbs(1, kLineA);
  p1.LaAbs(2, kLineB);
  p1.Li64(14, kNewVal);
  p1.Ld(8, 1, 0);        // warm Line A in C1 WB-L1D
  p1.Ld(9, 2, 0);        // warm Line B in C1 WB-L1D
  p1.Sd(14, 1, 0);       // WB-L1D store hit on Line A!
  p1.Sd(14, 2, 0);       // WB-L1D store hit on Line B!
  for (int i = 0; i < 48; ++i) p1.Addi(0, 0, 0);
  p1.FenceI();           // flush dirty Line A & B to shared RAM
  p1.EmitExit(MOSAIC_TOHOST);

  load_bytes(imem0, kRamBase, p0.Bytes());
  load_bytes(imem1, kRamBase, p1.Bytes());

  // Reset DUT cleanly for live dual-core phase
  ZeroInputs(dut);
  dut.rst = 1;
  for (int i = 0; i < 8; ++i) Step(dut, cyc);
  dut.rst = 0;
  dut.dual_cache_en_i = 1;
  dut.dual_unconv_mpp_en_i = 1;
  dut.dual_core_en_i = 0x1;  // Phase 1: run Core 0 only until Tile-L0 warmed + LR reservation live

  std::deque<PendingImem> c0_iq, c1_iq;
  std::deque<PendingDmem> c0_dq, c1_dq;
  bool c0_exited = false;
  bool c1_exited = false;

  int phase = 1;
  uint32_t c0_l0_inv_before_c1 = 0;
  bool c0_res_dropped_before_c1_bus_wr = false;
  bool c0_l0_inv_before_c1_bus_wr = false;
  uint32_t c1_bus_wr_before_drop = 0;

  auto write_strobed = [&](uint64_t addr, uint64_t wdata, uint8_t wstrb) -> AccessStatus {
    const uint64_t base = addr & ~7ULL;
    AccessStatus st = AccessStatus::kOk;
    for (int b = 0; b < 8; ++b) {
      if (wstrb & (1u << b)) {
        st = shared_dmem.Write(base + uint64_t(b), 1, (wdata >> (8 * b)) & 0xffULL);
        if (st != AccessStatus::kOk) return st;
      }
    }
    return st;
  };

  auto read_beat = [&](MemoryModel& m, uint64_t beat_base, uint64_t* out) -> AccessStatus {
    uint64_t v = 0;
    for (unsigned b = 0; b < 8; ++b) {
      uint64_t byte_v = 0;
      AccessStatus st = m.Read(beat_base + b, 1, &byte_v);
      if (st != AccessStatus::kOk) return st;
      v |= (byte_v & 0xffULL) << (8 * b);
    }
    *out = v;
    return AccessStatus::kOk;
  };

  auto service_dmem = [&](bool req_v, bool req_we, uint64_t addr, uint8_t size, uint8_t wstrb,
                          uint64_t wdata, bool amo, uint8_t amo_op, std::deque<PendingDmem>& q,
                          bool& exited, bool track_c1_wr) {
    if (!req_v) return;
    if (addr == MOSAIC_TOHOST && req_we) {
      exited = true;
      q.push_back({cyc + 2, 0, false});
      return;
    }
    if (track_c1_wr && (req_we || amo)) ++c1_bus_wr_before_drop;
    const uint64_t beat_base = addr & ~7ULL;
    const uint32_t nbytes = (size >= 3) ? 8u : (1u << size);
    uint64_t rdata = 0;
    AccessStatus st = AccessStatus::kOk;
    if (amo) {
      uint64_t old_v = 0;
      st = read_beat(shared_dmem, beat_base, &old_v);
      rdata = old_v;
      if (st == AccessStatus::kOk && amo_op != 2 && amo_op != 3) {
        uint64_t nv = (amo_op == 1) ? wdata : (old_v + wdata);
        st = shared_dmem.Write(addr, nbytes, nv);
      } else if (st == AccessStatus::kOk && amo_op == 3 && req_we) {
        st = write_strobed(addr, wdata, wstrb);
      }
    } else if (req_we) {
      st = write_strobed(addr, wdata, wstrb);
    } else {
      st = read_beat(shared_dmem, beat_base, &rdata);
    }
    q.push_back({cyc + 3, rdata, st != AccessStatus::kOk});
  };

  auto service_imem = [&](bool req_v, uint64_t addr, uint32_t id, uint32_t epoch,
                          MemoryModel& imem, std::deque<PendingImem>& q) {
    if (!req_v) return;
    uint64_t rdata = 0;
    AccessStatus st = read_beat(imem, addr, &rdata);
    const uint8_t len = ((rdata & 3u) == 3u) ? 4u : 2u;
    q.push_back({cyc + 1, rdata, st != AccessStatus::kOk, id, epoch, len});
  };

  for (uint64_t step = 0; step < 30000; ++step) {
    // Present ready responses
    if (!c0_iq.empty() && c0_iq.front().ready_cycle <= cyc) {
      dut.c0_imem_rsp_valid_i = 1;
      dut.c0_imem_rsp_rdata_i = c0_iq.front().data;
      dut.c0_imem_rsp_fault_i = c0_iq.front().fault;
      dut.c0_imem_rsp_id_i = c0_iq.front().id;
      dut.c0_imem_rsp_epoch_i = c0_iq.front().epoch;
      dut.c0_imem_rsp_len_i = c0_iq.front().len;
    } else {
      dut.c0_imem_rsp_valid_i = 0;
    }
    if (!c1_iq.empty() && c1_iq.front().ready_cycle <= cyc) {
      dut.c1_imem_rsp_valid_i = 1;
      dut.c1_imem_rsp_rdata_i = c1_iq.front().data;
      dut.c1_imem_rsp_fault_i = c1_iq.front().fault;
      dut.c1_imem_rsp_id_i = c1_iq.front().id;
      dut.c1_imem_rsp_epoch_i = c1_iq.front().epoch;
      dut.c1_imem_rsp_len_i = c1_iq.front().len;
    } else {
      dut.c1_imem_rsp_valid_i = 0;
    }
    if (!c0_dq.empty() && c0_dq.front().ready_cycle <= cyc) {
      dut.c0_dmem_rsp_valid_i = 1;
      dut.c0_dmem_rsp_rdata_i = c0_dq.front().data;
      dut.c0_dmem_rsp_fault_i = c0_dq.front().fault;
    } else {
      dut.c0_dmem_rsp_valid_i = 0;
    }
    if (!c1_dq.empty() && c1_dq.front().ready_cycle <= cyc) {
      dut.c1_dmem_rsp_valid_i = 1;
      dut.c1_dmem_rsp_rdata_i = c1_dq.front().data;
      dut.c1_dmem_rsp_fault_i = c1_dq.front().fault;
    } else {
      dut.c1_dmem_rsp_valid_i = 0;
    }

    dut.eval();

    const bool c0_ir_fire = dut.c0_imem_rsp_valid_i && dut.c0_imem_rsp_ready_o;
    const bool c1_ir_fire = dut.c1_imem_rsp_valid_i && dut.c1_imem_rsp_ready_o;
    const bool c0_dr_fire = dut.c0_dmem_rsp_valid_i && dut.c0_dmem_rsp_ready_o;
    const bool c1_dr_fire = dut.c1_dmem_rsp_valid_i && dut.c1_dmem_rsp_ready_o;

    const bool c0_ireq = dut.c0_imem_req_valid_o && dut.c0_imem_req_ready_i;
    const uint64_t c0_iaddr = dut.c0_imem_req_addr_o;
    const uint32_t c0_iid = dut.c0_imem_req_id_o;
    const uint32_t c0_iepoch = dut.c0_imem_req_epoch_o;

    const bool c1_ireq = dut.c1_imem_req_valid_o && dut.c1_imem_req_ready_i;
    const uint64_t c1_iaddr = dut.c1_imem_req_addr_o;
    const uint32_t c1_iid = dut.c1_imem_req_id_o;
    const uint32_t c1_iepoch = dut.c1_imem_req_epoch_o;

    const bool c0_dreq = dut.c0_dmem_req_valid_o && dut.c0_dmem_req_ready_i;
    const bool c0_dwe = dut.c0_dmem_req_we_o;
    const uint64_t c0_daddr = dut.c0_dmem_req_addr_o;
    const uint8_t c0_dsize = dut.c0_dmem_req_size_o;
    const uint8_t c0_dwstrb = dut.c0_dmem_req_wstrb_o;
    const uint64_t c0_dwdata = dut.c0_dmem_req_wdata_o;
    const bool c0_damo = dut.c0_dmem_req_amo_o;
    const uint8_t c0_damo_op = dut.c0_dmem_req_amo_op_o;

    const bool c1_dreq = dut.c1_dmem_req_valid_o && dut.c1_dmem_req_ready_i;
    const bool c1_dwe = dut.c1_dmem_req_we_o;
    const uint64_t c1_daddr = dut.c1_dmem_req_addr_o;
    const uint8_t c1_dsize = dut.c1_dmem_req_size_o;
    const uint8_t c1_dwstrb = dut.c1_dmem_req_wstrb_o;
    const uint64_t c1_dwdata = dut.c1_dmem_req_wdata_o;
    const bool c1_damo = dut.c1_dmem_req_amo_o;
    const uint8_t c1_damo_op = dut.c1_dmem_req_amo_op_o;

    Step(dut, cyc);

    if (c0_ir_fire) c0_iq.pop_front();
    if (c1_ir_fire) c1_iq.pop_front();
    if (c0_dr_fire) c0_dq.pop_front();
    if (c1_dr_fire) c1_dq.pop_front();

    service_imem(c0_ireq, c0_iaddr, c0_iid, c0_iepoch, imem0, c0_iq);
    service_imem(c1_ireq, c1_iaddr, c1_iid, c1_iepoch, imem1, c1_iq);
    service_dmem(c0_dreq, c0_dwe, c0_daddr, c0_dsize, c0_dwstrb, c0_dwdata, c0_damo, c0_damo_op,
                 c0_dq, c0_exited, false);
    service_dmem(c1_dreq, c1_dwe, c1_daddr, c1_dsize, c1_dwstrb, c1_dwdata, c1_damo, c1_damo_op,
                 c1_dq, c1_exited, (phase == 2));

    if (dut.o_c0_ev_trap_o || dut.o_c1_ev_trap_o) {
      Fail("wb_l1d_coh", "unexpected architectural trap during dual-core coherence test");
    }

    if (phase == 1) {
      if (dut.o_c0_mem_res_valid_o && dut.o_c0_unconv_l0_hit_cnt_o >= 1) {
        // Freeze Core 0 right after LR reservation + Tile-L0 warm, release Core 1!
        c0_l0_inv_before_c1 = dut.o_c0_unconv_l0_inv_cnt_o;
        dut.dual_core_en_i = 0x2;
        phase = 2;
      }
    } else if (phase == 2) {
      // Observe Core 0 reservation drop & Tile-L0 invalidation BEFORE Core 1 emits any bus write!
      if (c1_bus_wr_before_drop == 0) {
        if (!dut.o_c0_mem_res_valid_o) c0_res_dropped_before_c1_bus_wr = true;
        if (dut.o_c0_unconv_l0_inv_cnt_o > c0_l0_inv_before_c1) c0_l0_inv_before_c1_bus_wr = true;
      }
      if (c1_exited) {
        dut.dual_core_en_i = 0x1;  // Resume Core 0 to execute sc.d + ld Line A
        phase = 3;
      }
    } else if (phase == 3) {
      if (c0_exited) break;
    }
  }

  if (phase != 3 || !c0_exited || !c1_exited) {
    Fail("wb_l1d_coh", "timeout: phase=" + std::to_string(phase) +
                           " c0_exited=" + std::to_string(c0_exited) +
                           " c1_exited=" + std::to_string(c1_exited) +
                           " c0_commits=" + std::to_string(dut.o_c0_commit_ctr_o) +
                           " c1_commits=" + std::to_string(dut.o_c1_commit_ctr_o) +
                           " c0_l0_hits=" + std::to_string(dut.o_c0_unconv_l0_hit_cnt_o) +
                           " c0_res=" + std::to_string(int(dut.o_c0_mem_res_valid_o)));
  }

  if (!c0_res_dropped_before_c1_bus_wr) {
    Fail("wb_l1d_coh", "Core 1 WB-L1D store hit did NOT invalidate Core 0 LR/SC reservation prior to bus writeback!");
  }
  if (!c0_l0_inv_before_c1_bus_wr) {
    Fail("wb_l1d_coh", "Core 1 WB-L1D store hit did NOT invalidate Core 0 Tile-L0 prior to bus writeback!");
  }

  const uint64_t sc_status = read_u64(shared_dmem, kOutSc);
  const uint64_t loaded_val = read_u64(shared_dmem, kOutVal);
  if (sc_status == 0) {
    Fail("wb_l1d_coh", "Core 0 sc.d wrongly SUCCEEDED after Core 1 WB-L1D store hit!");
  }
  if (loaded_val != kNewVal) {
    Fail("wb_l1d_coh", "Core 0 loaded stale value 0x" + std::to_string(loaded_val) +
                           " instead of 0xDEADBEEFCAFEBABE!");
  }
}

}  // namespace

int main(int argc, char** argv) {
  Options opts;
  std::string err;
  if (!Options::Parse(argc, argv, &opts, &err)) {
    std::fprintf(stderr, "usage error: %s\n", err.c_str());
    return mosaic::kExitUsage;
  }
  if (opts.case_id.empty()) opts.case_id = "fusion.wide_coherence_spec";
  Verilated::commandArgs(argc, argv);

  Reporter rep(opts, "verilator");

  try {
    Vmosaic_wave10e_tb dut;
    uint64_t cyc = 0;

    ZeroInputs(dut);
    dut.rst = 1;
    for (int i = 0; i < 6; ++i) Step(dut, cyc);
    dut.rst = 0;
    dut.eval();

    RunWideUnitChecks(dut, cyc);
    rep.Check(true, "wide_unit_checks");
    RunLiveWbL1dCoherenceCheck(dut, cyc);
    rep.Check(true, "wb_l1d_tile_l0_coherence");

    char detail[256];
    std::snprintf(detail, sizeof(detail),
                  "cycles=%llu c0_l0_hits=%u c0_l0_invs=%u c0_commits=%u c1_commits=%u",
                  static_cast<unsigned long long>(cyc),
                  dut.o_c0_unconv_l0_hit_cnt_o,
                  dut.o_c0_unconv_l0_inv_cnt_o,
                  dut.o_c0_commit_ctr_o,
                  dut.o_c1_commit_ctr_o);
    return rep.Finish("PASS", detail);
  } catch (const std::exception& e) {
    rep.Check(false, e.what());
    return rep.Finish("FAIL", e.what());
  }
}
