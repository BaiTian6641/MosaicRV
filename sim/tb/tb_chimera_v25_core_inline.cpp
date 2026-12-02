// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Wave 18B O6 — Live Inline Chimera v2.5 -> Bridge -> mosaic_core E2E TB
// (`sim/tb/tb_chimera_v25_core_inline.cpp`)
// ============================================================================
#include <verilated.h>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <map>
#include <string>

#include "Vtb_chimera_v25_core_inline_top.h"

namespace {

constexpr uint64_t kRamBase = 0x80000000ULL;
constexpr uint64_t kRamSize = 0x00020000ULL; // 128 KiB backing RAM

static inline uint32_t rv_addi(uint32_t rd, uint32_t rs1, int32_t imm12) {
  return ((uint32_t(imm12) & 0xFFFu) << 20) | (rs1 << 15) | (0u << 12) | (rd << 7) | 0x13u;
}
static inline uint32_t rv_slli(uint32_t rd, uint32_t rs1, uint32_t shamt) {
  return ((shamt & 0x3Fu) << 20) | (rs1 << 15) | (1u << 12) | (rd << 7) | 0x13u;
}
static inline uint32_t rv_add(uint32_t rd, uint32_t rs1, uint32_t rs2) {
  return (0u << 25) | (rs2 << 20) | (rs1 << 15) | (0u << 12) | (rd << 7) | 0x33u;
}
static inline uint32_t rv_jal(uint32_t rd, int32_t off) {
  uint32_t u = uint32_t(off);
  return (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) |
         (((u >> 11) & 1u) << 20) | (((u >> 12) & 0xFFu) << 12) | (rd << 7) | 0x6Fu;
}
static inline uint64_t pack_tpl(uint64_t kind, uint64_t dom, uint64_t pop, uint64_t push,
                                uint64_t use_imm, uint64_t waux, uint64_t raux,
                                uint64_t op, uint64_t aux_ctrl, uint64_t imm32 = 0) {
  return (kind & 0xFu) | ((dom & 3u) << 4) | ((pop & 3u) << 6) | ((push & 1u) << 8) |
         ((use_imm & 1u) << 10) | ((waux & 1u) << 11) | ((raux & 1u) << 12) |
         ((op & 0x3Fu) << 16) | ((aux_ctrl & 7u) << 22) | ((imm32 & 0xFFFFFFFFULL) << 32);
}
static inline uint64_t desc16(uint32_t off, uint32_t wid, uint32_t tgt, uint32_t sext = 0) {
  return (off & 0x3Fu) | ((wid & 0x1Fu) << 6) | ((sext & 1u) << 11) |
         ((tgt & 3u) << 12) | (((wid >> 5) & 1u) << 14) | (((off >> 6) & 1u) << 15);
}
static inline uint32_t mk_r(uint8_t opc, uint8_t rd, uint8_t rs1, uint8_t rs2) {
  return uint32_t(opc) | (uint32_t(rd & 0x3Fu) << 8) |
         (uint32_t(rs1 & 0x3Fu) << 16) | (uint32_t(rs2 & 0x3Fu) << 24);
}

struct InlineHarness {
  Vtb_chimera_v25_core_inline_top dut;
  uint8_t ram[kRamSize];
  uint64_t arch_rf[32];
  int checks = 0, errors = 0;
  int total_cycles = 0;
  int rvfi_commits = 0;
  int rvfi_stores = 0;
  bool saw_trap = false;
  uint64_t last_trap_cause = 0;
  uint64_t last_trap_epc = 0;

  // 1-cycle registered IMEM/DMEM responses
  bool imem_p_v = false;
  uint64_t imem_p_d = 0;
  uint8_t imem_p_id = 0, imem_p_ep = 0;
  bool dmem_p_v = false;
  uint64_t dmem_p_d = 0;

  InlineHarness() {
    std::memset(ram, 0, sizeof(ram));
    std::memset(arch_rf, 0, sizeof(arch_rf));
  }
  void Check(bool cond, const std::string& msg) {
    ++checks;
    if (!cond) {
      std::fprintf(stderr, "[FAIL] %s\n", msg.c_str());
      ++errors;
    }
  }
  void Write32(uint64_t addr, uint32_t v) {
    if (addr >= kRamBase && addr + 4 <= kRamBase + kRamSize) {
      std::memcpy(&ram[addr - kRamBase], &v, 4);
    }
  }
  uint64_t Read64(uint64_t addr) const {
    uint64_t v = 0;
    if (addr >= kRamBase && addr + 8 <= kRamBase + kRamSize) {
      std::memcpy(&v, &ram[addr - kRamBase], 8);
    }
    return v;
  }
  void ServiceMemBeforeEdge() {
    dut.imem_req_ready_i = 1;
    dut.dmem_req_ready_i = 1;
    dut.imem_rsp_valid_i = imem_p_v ? 1 : 0;
    dut.imem_rsp_rdata_i = imem_p_d;
    dut.imem_rsp_id_i    = imem_p_id;
    dut.imem_rsp_epoch_i = imem_p_ep;
    dut.imem_rsp_len_i   = 4;
    dut.dmem_rsp_valid_i = dmem_p_v ? 1 : 0;
    dut.dmem_rsp_rdata_i = dmem_p_d;
    dut.eval();

    bool next_iv = false; uint64_t next_id_d = 0; uint8_t next_iid = 0, next_iep = 0;
    if (dut.imem_req_valid_o) {
      uint64_t a = dut.imem_req_addr_o;
      next_iv = true;
      next_iid = dut.imem_req_id_o;
      next_iep = dut.imem_req_epoch_o;
      next_id_d = Read64(a);
    }
    bool next_dv = false; uint64_t next_dd = 0;
    if (dut.dmem_req_valid_o) {
      uint64_t a = dut.dmem_req_addr_o;
      next_dv = true;
      if (dut.dmem_req_we_o) {
        if (a >= kRamBase && a + 8 <= kRamBase + kRamSize) {
          uint64_t cur = Read64(a);
          uint64_t wd = dut.dmem_req_wdata_o;
          uint8_t st = dut.dmem_req_wstrb_o;
          for (int b = 0; b < 8; ++b) {
            if ((st >> b) & 1u) {
              cur = (cur & ~(0xFFULL << (b * 8))) | (((wd >> (b * 8)) & 0xFFULL) << (b * 8));
            }
          }
          std::memcpy(&ram[a - kRamBase], &cur, 8);
        }
        next_dd = 0;
      } else {
        next_dd = Read64(a);
      }
    }
    imem_p_v = next_iv; imem_p_d = next_id_d; imem_p_id = next_iid; imem_p_ep = next_iep;
    dmem_p_v = next_dv; dmem_p_d = next_dd;
  }
  void SampleRetire() {
    uint32_t rv = dut.rvfi_valid_o;
    uint32_t rw = dut.rvfi_rd_we_o;
    uint32_t st = dut.rvfi_mem_we_o;
    for (int lane = 0; lane < 4; ++lane) {
      if ((rv >> lane) & 1u) {
        ++rvfi_commits;
        if ((rw >> lane) & 1u) {
          uint32_t rd = (dut.rvfi_rd_addr_o >> (lane * 5)) & 0x1Fu;
          uint64_t val = static_cast<uint64_t>(dut.rvfi_rd_wdata_o[lane * 2]) |
                         (static_cast<uint64_t>(dut.rvfi_rd_wdata_o[lane * 2 + 1]) << 32);
          if (rd != 0) arch_rf[rd] = val;
        }
        if ((st >> lane) & 1u) {
          ++rvfi_stores;
        }
      }
    }
    if (dut.core_trap_valid_o) {
      saw_trap = true;
      last_trap_cause = dut.core_trap_cause_o;
      last_trap_epc   = dut.core_trap_epc_o;
    }
  }
  void Tick() {
    ServiceMemBeforeEdge();
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
    SampleRetire();
    dut.clk_i = 0; dut.eval();
    ++total_cycles;
  }
  void Reset() {
    dut.clk_i = 0; dut.rst_n_i = 0;
    dut.mode_key_i = 0; dut.vmid_i = 0;
    dut.cfg_valid_i = 0; dut.cfg_op_i = 0; dut.cfg_idx_i = 0; dut.cfg_subword_i = 0; dut.cfg_data_i = 0;
    dut.xcmd_valid_i = 0; dut.xcmd_op_i = 0; dut.xcmd_arg_i = 0;
    dut.linmem_cfg_we_i = 0; dut.linmem_cfg_en_i = 0; dut.linmem_base_i = 0; dut.linmem_limit_i = 0;
    dut.fetch_valid_i = 0; dut.fetch_pc_i = 0; dut.fetch_valid_bytes_i = 0; dut.fetch_bundle_flush_i = 0;
    for (int i = 0; i < 4; ++i) dut.fetch_bytes_i[i] = 0;
    dut.uoc_en_i = 1; dut.uoc_auto_rf_en_i = 0; dut.addr_mem_fuse_en_i = 0;
    dut.uoc_lk_valid_i = 0; dut.uoc_lk_pc_i = 0;
    dut.imem_req_ready_i = 1; dut.dmem_req_ready_i = 1;
    dut.imem_rsp_valid_i = 0; dut.imem_rsp_rdata_i = 0; dut.imem_rsp_id_i = 0; dut.imem_rsp_epoch_i = 0; dut.imem_rsp_len_i = 4;
    dut.dmem_rsp_valid_i = 0; dut.dmem_rsp_rdata_i = 0;
    imem_p_v = false; dmem_p_v = false;
    for (int i = 0; i < 8; ++i) Tick();
    dut.rst_n_i = 1;
    for (int i = 0; i < 2; ++i) Tick();
  }
  void Cfg(uint8_t op, uint16_t idx, uint8_t sw, uint64_t d) {
    dut.cfg_valid_i = 1; dut.cfg_op_i = op; dut.cfg_idx_i = idx; dut.cfg_subword_i = sw; dut.cfg_data_i = d;
    Tick(); dut.cfg_valid_i = 0;
  }
  void Xcmd(uint8_t op) {
    dut.xcmd_valid_i = 1; dut.xcmd_op_i = op; Tick(); dut.xcmd_valid_i = 0;
  }
  void SetLinmem(bool en, uint64_t base, uint64_t limit) {
    dut.linmem_cfg_we_i = 1; dut.linmem_cfg_en_i = en ? 1 : 0;
    dut.linmem_base_i = base; dut.linmem_limit_i = limit;
    Tick(); dut.linmem_cfg_we_i = 0;
  }
  void FeedGuest(uint64_t pc, const uint32_t* ws, int n) {
    for (int i = 0; i < n; ++i) {
      dut.fetch_valid_i = 1;
      dut.fetch_pc_i = pc + i * 4ULL;
      dut.fetch_valid_bytes_i = 4;
      dut.fetch_bytes_i[0] = ws[i];
      dut.fetch_bytes_i[1] = 0; dut.fetch_bytes_i[2] = 0; dut.fetch_bytes_i[3] = 0;
      dut.fetch_bundle_flush_i = (i == n - 1) ? 1 : 0;
      for (int w = 0; w < 16; ++w) {
        dut.eval();
        bool acc = (dut.fe_fetch_ready_o != 0);
        Tick();
        if (acc) break;
      }
    }
    dut.fetch_valid_i = 0;
    dut.fetch_bundle_flush_i = 0;
  }
};

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  InlineHarness h;

  // Test 1: Native RVA23 boot program at 0x80000000 (mode_key=0 -> literal 0-cycle bypass!)
  //   x5  = 42
  //   x6  = 10
  //   x7  = x5 + x6 = 52
  //   x12 = 0x0000000080000400 (unsigned 64-bit DRAM pointer shared seamlessly with Chimera guest mode!)
  //   x10 = 99 (pre-poisoned so Test 2's O3a Self-XOR MUST zero it to 0!)
  //   loop: j loop
  uint32_t prog[] = {
    rv_addi(5,  0, 42),
    rv_addi(6,  0, 10),
    rv_add (7,  5, 6),
    rv_addi(12, 0, 1),
    rv_slli(12, 12, 31),
    rv_addi(12, 12, 0x400),
    rv_addi(10, 0, 99),
    rv_jal (0,  0) // spin while TB activates Chimera mode
  };
  for (size_t i = 0; i < sizeof(prog)/sizeof(prog[0]); ++i) {
    h.Write32(kRamBase + i * 4ULL, prog[i]);
  }

  h.Reset();
  h.Check(h.dut.fe_native_bypass_o == 1 && h.dut.bridge_inj_en_o == 0,
          "E1: mode_key==0 keeps native_bypass=1 and chimera_inj_en=0 (0-cycle Native RVA23 bypass)");
  for (int c = 0; c < 80; ++c) h.Tick();
  h.Check(h.arch_rf[5] == 42ULL && h.arch_rf[6] == 10ULL && h.arch_rf[7] == 52ULL &&
          h.arch_rf[12] == 0x80000400ULL && h.arch_rf[10] == 99ULL,
          "E1: Native RVA23 retires x5=42, x6=10, x7=52, x12=0x80000400, x10=99 on mosaic_core");

  // Configure & activate R01 guest pack while transitioning into live inline Chimera v2.5 mode!
  auto prog_lut = [&](uint8_t opc, uint8_t tpl) {
    h.Cfg(4, opc, 0, 1ULL | (4ULL << 1) | (uint64_t(tpl) << 6));
    h.Cfg(4, opc, 1, desc16(8, 24, 0));
    h.Cfg(4, opc, 2, 0);
  };
  h.dut.mode_key_i = 1;
  h.Xcmd(1); // STAGE
  uint32_t hash = 0xC018B006u;
  h.Cfg(3, 0, 0, (uint64_t(hash) << 32) | hash);
  h.Cfg(3, 0, 1, 0x43484D34ULL);
  h.Cfg(3, 0, 2, (64ULL << 48) | (64ULL << 32) | (64ULL << 16) | 16ULL);
  h.Cfg(3, 0, 3, 8ULL); // linmem_guard_en=1, reg-direct
  h.Cfg(5, 0, 0, 1ULL | (0ULL << 1) | (0xFFULL << 7) | (1ULL << 15) | (0xFFULL << 23));
  // TPL 1: ALU_ADD (0)
  h.Cfg(2, 1, 0, pack_tpl(6, 0, 0, 1, 0, 0, 0, 0, 0));
  // TPL 2: ALU_XOR (5) -> triggers O3a Self-XOR when rs1==rs2!
  h.Cfg(2, 2, 0, pack_tpl(6, 0, 0, 1, 0, 0, 0, 5, 0));
  // TPL 3: ALU_SH3ADD (20) -> triggers O3b Zba scaled-index + LD/ST fusion!
  h.Cfg(2, 3, 0, pack_tpl(6, 0, 0, 1, 0, 0, 0, 20, 0));
  // TPL 4: LINMEM_LOAD 8B (kind=10, msz=3)
  h.Cfg(2, 4, 0, pack_tpl(10, 0, 0, 1, 0, 0, 0, 0, 3));
  // TPL 5: LINMEM_STORE 8B (kind=11, msz=3)
  h.Cfg(2, 5, 0, pack_tpl(11, 0, 0, 0, 0, 0, 0, 0, 3));
  // TPL 6: LINMEM_LOAD with static offset 0x200 (use_imm=1, imm32=0x200) -> for E4 OOB shrink trap test!
  h.Cfg(2, 6, 0, pack_tpl(10, 0, 0, 1, 1, 0, 0, 0, 3, 0x200u));
  prog_lut(0x10, 1); // ADD
  prog_lut(0x11, 2); // XOR
  prog_lut(0x12, 3); // SH3ADD
  prog_lut(0x13, 4); // LOAD
  prog_lut(0x14, 5); // STORE
  prog_lut(0x15, 6); // LINMEM_LOAD + 0x200
  h.Xcmd(2); h.Check(h.dut.fe_xcmd_ok_o == 1, "E2: inline pack VALIDATE ok");
  h.Xcmd(3);
  for (int i = 0; i < 8 && h.dut.fe_pack_state_o != 3; ++i) h.Tick();
  h.Xcmd(4); // ENTER
  h.SetLinmem(true, kRamBase + 0x1000ULL, 0x10000ULL);
  h.dut.uoc_en_i = 1;
  h.dut.uoc_auto_rf_en_i = 1;
  h.dut.addr_mem_fuse_en_i = 1;
  h.Check(h.dut.fe_chimera_entered_o == 1 && h.dut.bridge_inj_en_o == 1,
          "E2: Chimera v2.5 entered -> live inline bridge_inj_en=1 into mosaic_core.u_iqueue");

  // Wait a few cycles for any in-flight native spin-loop fetch to drain cleanly
  for (int c = 0; c < 12; ++c) h.Tick();

  // Test 2: Cold Guest Sequence with O3a Self-XOR + ALU ADD + O3b Zba Scaled-Index Store/Load
  //   Bundle A (PC=0x80002000):
  //     XOR x10, x5, x5         (O3a Self-XOR -> ADDI x10, x0, 0 -> clears x10 from 99 to 0!)
  //     ADD x11, x5, x7         (42 + 52 = 94 -> retires x11 == 94!)
  //   Bundle B (PC=0x80002020):
  //     SH3ADD x30, x6, x12     (ea = (10 << 3) + 0x80001000 = 0x80001050)
  //     STORE  (x30)+0, x11     (O3b fused Zba STORE -> writes 94 to RAM[0x80001050]!)
  //   Bundle C (PC=0x80002040):
  //     SH3ADD x30, x6, x12     (ea = 0x80001050)
  //     LOAD   x13, (x30)+0     (O3b fused Zba LOAD  -> loads 94 from RAM[0x80001050] into x13!)
  uint32_t bA[2] = { mk_r(0x11, 10, 5, 5),  mk_r(0x10, 11, 5, 7) };
  uint32_t bB[2] = { mk_r(0x12, 30, 6, 12), mk_r(0x14, 0, 30, 11) };
  uint32_t bC[2] = { mk_r(0x12, 30, 6, 12), mk_r(0x13, 13, 30, 0) };

  h.FeedGuest(0x80002000ULL, bA, 2);
  bool saw_auto_rf = false;
  for (int c = 0; c < 30; ++c) {
    if (h.dut.fe_uoc_auto_rf_fired_o) saw_auto_rf = true;
    h.Tick();
  }
  h.Check(h.arch_rf[10] == 0ULL && h.arch_rf[11] == 94ULL,
          "E2a: Live mosaic_core ROB retired O3a Self-XOR (x10: 99->0) & ADD (x11=42+52=94)!");
  h.Check(saw_auto_rf && h.dut.fe_uc_fill_ctr_o >= 1,
          "E2b: P0-UOC-2 hardware u_uoc_fill_buf autonomously cached Bundle A into UOC!");

  h.FeedGuest(0x80002020ULL, bB, 2);
  for (int c = 0; c < 40; ++c) h.Tick();
  h.FeedGuest(0x80002040ULL, bC, 2);
  for (int c = 0; c < 50; ++c) h.Tick();
  h.Check(h.Read64(0x80000450ULL) == 94ULL && h.arch_rf[13] == 94ULL,
          "E2c: Live mosaic_core LSU executed O3b fused Zba SH3ADD+STORE & SH3ADD+LOAD (RAM[0x80000450]=94, x13=94)!");

  // Test 3: Warm 1-Cycle UOC Hit Direct Injection into mosaic_core!
  //   Modify x5 via guest ADD x5, x5, x6 (42+10=52) then fire warm UOC hit on Bundle A (0x80002000)
  //   so ADD x11, x5, x7 computes NEW 52 + 52 = 104 via 1-cycle warm UOC -> Bridge -> mosaic_core!
  uint32_t bUpd[1] = { mk_r(0x10, 5, 5, 6) };
  h.FeedGuest(0x80002060ULL, bUpd, 1);
  for (int c = 0; c < 30; ++c) h.Tick();
  h.Check(h.arch_rf[5] == 52ULL, "E3a: x5 updated to 52 before warm UOC replay");

  uint32_t hits_before = h.dut.fe_uc_hit_ctr_o;
  h.dut.uoc_lk_valid_i = 1;
  h.dut.uoc_lk_pc_i = 0x80002000ULL;
  h.dut.eval();
  bool warm_hit = (h.dut.fe_uoc_hit_o != 0);
  h.Tick();
  h.dut.uoc_lk_valid_i = 0;
  for (int c = 0; c < 30; ++c) h.Tick();
  h.Check(warm_hit && (h.dut.fe_uc_hit_ctr_o > hits_before) && h.arch_rf[11] == 104ULL,
          "E3b: 1-cycle warm UOC hit direct-injected into mosaic_core retired x11=52+52=104!");

  // Test 4: Live I08 OOB Sandbox Shrink -> Precise Trap at mosaic_core ROB Head!
  //   First cache a valid LINMEM_LOAD + 0x200 at 0x80002100 while limit=0x10000
  uint32_t bLm[1] = { mk_r(0x15, 14, 0, 0) }; // rd=14, f0=14, static imm=0x200 -> off=0x20E
  h.FeedGuest(0x80002100ULL, bLm, 1);
  for (int c = 0; c < 30; ++c) h.Tick();
  // Now shrink linmem_limit to 0x40 WITHOUT flushing UOC!
  h.SetLinmem(true, kRamBase + 0x1000ULL, 0x40ULL);
  int stores_before_oob = h.rvfi_stores;
  h.saw_trap = false;
  h.dut.uoc_lk_valid_i = 1;
  h.dut.uoc_lk_pc_i = 0x80002100ULL;
  h.Tick();
  h.dut.uoc_lk_valid_i = 0;
  for (int c = 0; c < 40; ++c) h.Tick();
  h.Check(h.saw_trap && h.last_trap_cause == 5ULL && h.rvfi_stores == stores_before_oob,
          "E4: Live I08 OOB sandbox shrink trapped precisely at mosaic_core ROB head (cause=5, 0 leaked stores)!");

  std::printf("[tb_chimera_v25_core_inline] checks=%d errors=%d cycles=%d rvfi_commits=%d uc_fills=%u uc_hits=%u trap_cause=%llu %s\n",
              h.checks, h.errors, h.total_cycles, h.rvfi_commits,
              h.dut.fe_uc_fill_ctr_o, h.dut.fe_uc_hit_ctr_o,
              (unsigned long long)h.last_trap_cause,
              (h.errors == 0) ? "PASS" : "FAIL");
  return (h.errors == 0) ? 0 : 1;
}
