// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w25_5_mcu_family.cpp -- Wave 25.5 Track 2 Live Verilator MCU Family Suite.
//
// Multi-target production RTL verification harness (select via -DTARGET_*):
//   1. TARGET_W1_NOVPU : W1-Chimera-MCU (VPU_EN=0, NANO_UOC_ENTRIES=0)
//        - Full RV64IMCB+Zicsr (16-bit RVC, Zba/Zbb/Zbs, M, CSRs, 4 KiB D-TCM, RAM)
//        - Zero-cycle native bypass & root warm-ICG sleep (`warm_clk_en==0`)
//        - R16 Phase-1 CRC-32C tamper & truncated-load fail-closed (`PACK_EMPTY`)
//        - Single-bank `SWITCH_BANK` reject (`FAULT_CTRL_BAD_STATE=16`) & lock (`18`)
//        - Live W3C `.wasm`-style `loop / body / br_if 0 / end` on 16x48b C-Stack
//        - 66-bit wrap-safe I08 linear-memory OOB & 64-bit wrap-attack trap
//   2. TARGET_W1_VPU   : W1-Chimera-MCU (VPU_EN=1, VEC_FP64_MODE=0, VLEN=128)
//        - Live RVV 1.0 VLEN=128 Int32 (`vadd.vv`, `vmul.vv`) & FP32 (`vfadd.vv`)
//        - Live Wasm `v128` (`i32x4.add`) via Chimera-Nano -> lean 1x128b VPU
//        - Negative control: FP64 vector op traps (`fp64_trap_seen==1, mcause==2`)
//   3. TARGET_W2_MCU   : W2-MCU (canonical mosaic_core p2 W2 + MANDATORY VLEN=128
//                        + side-by-side Chimera-Nano EMIT_W=2, UOC=32)
//        - Live compiled RV64IMACV kernel (`vsetvli`, `vadd.vv`, scalar compute)
//        - Elaborated W2 geometry & mandatory VLENB==16 (`VLEN=128`) check
//        - Warm 32-entry UOC hits (`pmu_uoc_hits > 0`) + R16 CRC-32C + C-Stack
//   4. TARGET_W2_POD   : W2 Pod (2xW1 <-> 1xW2 <-> D=2 DCLS + 4K+4K <-> 8K
//                        Tile-L0 + 2x Chimera-Nano + SINGLE Shared VLEN=128 VPU)
//        - Concurrent SPLIT dual-slice RV + Wasm + overlapping Shared-VPU streams
//          with 0 cross-slice VRF corruption (`s0_grants>0 && s1_grants>0`)
//        - SPLIT (4K+4K SWMR) <-> FUSED (8K pa[6]-interleaved + 0-stall VPU)
//        - D=2 DCLS LOCKSTEP clean execution + 5/5 core fault injections +
//          shared-VPU DCLS fault injection (`dcls_escaped_stores == 0`)
// ============================================================================

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <iostream>
#include <map>
#include <string>
#include <vector>

#include "verilated.h"

#if defined(TARGET_W1_NOVPU) || defined(TARGET_W1_VPU)
#include "Vw1_chimera_mcu_top.h"
#elif defined(TARGET_W2_MCU)
#include "Vw2_chimera_mcu_top.h"
#elif defined(TARGET_W2_POD)
#include "Vw2_pod_top.h"
#else
#error "Define one of TARGET_W1_NOVPU, TARGET_W1_VPU, TARGET_W2_MCU, TARGET_W2_POD"
#endif

// ============================================================================
// Common ISA & Castagnoli CRC-32C Helpers
// ============================================================================
static uint32_t crc32c_byte(uint32_t crc, uint8_t data) {
  crc ^= uint32_t(data);
  for (int b = 0; b < 8; ++b) {
    if (crc & 1U) crc = (crc >> 1) ^ 0x82F63B78U;
    else          crc = (crc >> 1);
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

// RISC-V instruction encoders
static uint32_t enc_r(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
}
static uint32_t enc_i(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return ((uint32_t(imm) & 0xFFFU) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
}
static uint32_t enc_s(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) {
  uint32_t u = uint32_t(imm) & 0xFFFU;
  return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((u & 0x1FU) << 7) | op;
}
static uint32_t enc_u(uint32_t imm20, uint32_t rd, uint32_t op) {
  return (imm20 << 12) | (rd << 7) | op;
}
static uint32_t enc_b(int32_t off, uint32_t rs2, uint32_t rs1, uint32_t f3) {
  uint32_t u = uint32_t(off);
  return (((u >> 12) & 1U) << 31) | (((u >> 5) & 0x3FU) << 25) | (rs2 << 20) |
         (rs1 << 15) | (f3 << 12) | (((u >> 1) & 0xFU) << 8) | (((u >> 11) & 1U) << 7) | 0x63U;
}
static uint32_t enc_j(int32_t off, uint32_t rd) {
  uint32_t u = uint32_t(off);
  return (((u >> 20) & 1U) << 31) | (((u >> 1) & 0x3FFU) << 21) | (((u >> 11) & 1U) << 20) |
         (((u >> 12) & 0xFFU) << 12) | (rd << 7) | 0x6FU;
}
static uint32_t enc_vsetivli(uint32_t rd, uint32_t uimm5, uint32_t vtype10) {
  return (3U << 30) | ((vtype10 & 0x3FFU) << 20) | ((uimm5 & 0x1FU) << 15) | (7U << 12) | (rd << 7) | 0x57U;
}
static uint32_t enc_opv(uint32_t f6, uint32_t vm, uint32_t vs2, uint32_t vs1, uint32_t f3, uint32_t vd) {
  return (f6 << 26) | ((vm & 1U) << 25) | (vs2 << 20) | (vs1 << 15) | (f3 << 12) | (vd << 7) | 0x57U;
}

// Sparse byte-addressable RAM model
struct ByteRam {
  std::map<uint64_t, uint8_t> mem;
  void write8(uint64_t a, uint8_t v) { mem[a] = v; }
  void write16(uint64_t a, uint16_t v) {
    write8(a, uint8_t(v & 0xFFU));
    write8(a + 1, uint8_t((v >> 8) & 0xFFU));
  }
  void write32(uint64_t a, uint32_t v) {
    for (int i = 0; i < 4; ++i) write8(a + i, uint8_t((v >> (i * 8)) & 0xFFU));
  }
  void write64(uint64_t a, uint64_t v) {
    for (int i = 0; i < 8; ++i) write8(a + i, uint8_t((v >> (i * 8)) & 0xFFU));
  }
  uint8_t read8(uint64_t a) const {
    auto it = mem.find(a);
    return (it == mem.end()) ? 0 : it->second;
  }
  uint64_t read64(uint64_t a) const {
    uint64_t r = 0;
    for (int i = 0; i < 8; ++i) r |= uint64_t(read8(a + i)) << (i * 8);
    return r;
  }
  void write_strb64(uint64_t a, uint64_t data, uint8_t strb) {
    uint64_t base = a & ~7ULL;
    for (int i = 0; i < 8; ++i) {
      if ((strb >> i) & 1U) write8(base + i, uint8_t((data >> (i * 8)) & 0xFFU));
    }
  }
};

// Chimera-Nano LUT & TPL descriptor builders
static uint64_t make_lut(bool valid, uint8_t cs_op, uint8_t glen, uint8_t ucnt, uint8_t tpl_base,
                         bool is_v128 = false, bool is_mem = false, uint8_t msz = 0, uint64_t cs_imm = 0) {
  return (uint64_t(valid ? 1 : 0)) |
         (uint64_t(cs_op & 7U) << 1) |
         (uint64_t(glen & 15U) << 4) |
         (uint64_t(ucnt & 3U) << 8) |
         (uint64_t(tpl_base) << 10) |
         (uint64_t(is_v128 ? 1 : 0) << 18) |
         (uint64_t(is_mem ? 1 : 0) << 19) |
         (uint64_t(msz & 15U) << 20) |
         ((cs_imm & 0xFFFFFFFFFFULL) << 24);
}
static uint64_t make_tpl(uint32_t base_insn, uint8_t patch_mode = 0, uint8_t byte_off = 1) {
  return uint64_t(base_insn) | (uint64_t(patch_mode & 15U) << 32) | (uint64_t(byte_off & 7U) << 36);
}

static int g_pass = 0;
static int g_fail = 0;
#define CHECK(cond, msg)                                                                           \
  do {                                                                                             \
    if (cond) {                                                                                    \
      ++g_pass;                                                                                    \
      std::printf("  [PASS] %s\n", (msg));                                                         \
    } else {                                                                                       \
      ++g_fail;                                                                                    \
      std::fprintf(stderr, "  [FAIL] %s (line %d)\n", (msg), __LINE__);                            \
    }                                                                                              \
  } while (0)

// ============================================================================
// TARGET 1 & 2: W1-Chimera-MCU (VPU_EN=0 and VPU_EN=1)
// ============================================================================
#if defined(TARGET_W1_NOVPU) || defined(TARGET_W1_VPU)

struct W1Harness {
  Vw1_chimera_mcu_top dut;
  ByteRam ram;
  uint64_t cyc = 0;
  bool imem_pend = false;
  uint64_t imem_addr = 0;
  bool dmem_pend = false;
  bool dmem_we = false;
  uint64_t dmem_addr = 0;
  uint64_t dmem_wdata = 0;
  uint8_t dmem_wstrb = 0;
  uint64_t warm_clk_on_native_cnt = 0;

  void step() {
    dut.imem_req_ready_i = 1;
    dut.dmem_req_ready_i = 1;
    dut.imem_rsp_valid_i = imem_pend ? 1 : 0;
    dut.imem_rsp_rdata_i = imem_pend ? ram.read64(imem_addr) : 0;
    dut.imem_rsp_fault_i = 0;

    dut.dmem_rsp_valid_i = dmem_pend ? 1 : 0;
    dut.dmem_rsp_rdata_i = (dmem_pend && !dmem_we) ? ram.read64(dmem_addr & ~7ULL) : 0;
    dut.dmem_rsp_fault_i = 0;

    dut.eval();
    if (dut.rst_ni && dut.chim_mode_key_i == 0 && !dut.chim_cfg_valid_i && !dut.chim_xcmd_valid_i &&
        !dut.chim_linmem_chk_v_i && dut.chim_warm_clk_en_o) {
      ++warm_clk_on_native_cnt;
    }

    bool next_imem = (dut.imem_req_valid_o && dut.imem_req_ready_i);
    uint64_t next_iaddr = dut.imem_req_addr_o;
    bool next_dmem = (dut.dmem_req_valid_o && dut.dmem_req_ready_i);
    bool next_dwe = dut.dmem_req_we_o;
    uint64_t next_daddr = dut.dmem_req_addr_o;
    uint64_t next_dwdata = dut.dmem_req_wdata_o;
    uint8_t next_dwstrb = dut.dmem_req_wstrb_o;

    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
    ++cyc;

    if (dmem_pend && dmem_we) {
      ram.write_strb64(dmem_addr, dmem_wdata, dmem_wstrb);
    }
    imem_pend = next_imem;
    imem_addr = next_iaddr;
    dmem_pend = next_dmem;
    dmem_we = next_dwe;
    dmem_addr = next_daddr;
    dmem_wdata = next_dwdata;
    dmem_wstrb = next_dwstrb;
  }

  void reset(int n = 4) {
    dut.rst_ni = 0;
    dut.clk_i = 0;
    dut.dft_scan_en_i = 0;
    dut.admit_hold_i = 0;
    dut.irq_msip_i = 0;
    dut.irq_mtip_i = 0;
    dut.irq_meip_i = 0;
    dut.mtime_i = 0;
    dut.chim_mode_key_i = 0;
    dut.chim_hw_caps_i = 0xFF;
    dut.chim_cfg_lock_i = 0;
    dut.chim_cfg_valid_i = 0;
    dut.chim_xcmd_valid_i = 0;
    dut.chim_linmem_chk_v_i = 0;
    dut.vrf_ext_wr_en_i = 0;
    dut.vrf_ext_rd_en_i = 0;
    imem_pend = dmem_pend = false;
    for (int i = 0; i < n; ++i) step();
    dut.rst_ni = 1;
    dut.eval();
  }

  uint64_t read_reg(uint8_t r) {
    dut.dbg_reg_addr_i = r;
    dut.eval();
    return dut.dbg_reg_data_o;
  }

  void send_xcmd(uint8_t op, uint64_t arg = 0) {
    dut.chim_xcmd_valid_i = 1;
    dut.chim_xcmd_op_i = op;
    dut.chim_xcmd_arg_i = arg;
    step();
    dut.chim_xcmd_valid_i = 0;
    dut.eval();
  }

  void send_cfg(uint8_t op, uint8_t idx, uint64_t data) {
    dut.chim_cfg_valid_i = 1;
    dut.chim_cfg_op_i = op;
    dut.chim_cfg_idx_i = idx;
    dut.chim_cfg_data_i = data;
    step();
    dut.chim_cfg_valid_i = 0;
    dut.eval();
  }

  void vrf_write(uint8_t reg, uint32_t w0, uint32_t w1, uint32_t w2, uint32_t w3) {
    dut.vrf_ext_wr_en_i = 1;
    dut.vrf_ext_wr_addr_i = reg;
    dut.vrf_ext_wr_data_i[0] = w0;
    dut.vrf_ext_wr_data_i[1] = w1;
    dut.vrf_ext_wr_data_i[2] = w2;
    dut.vrf_ext_wr_data_i[3] = w3;
    step();
    dut.vrf_ext_wr_en_i = 0;
    dut.eval();
  }

  void vrf_read(uint8_t reg, uint32_t out[4]) {
    dut.vrf_ext_rd_en_i = 1;
    dut.vrf_ext_rd_addr_i = reg;
    step();
    dut.vrf_ext_rd_en_i = 0;
    dut.eval();
    for (int i = 0; i < 4; ++i) out[i] = dut.vrf_ext_rd_data_o[i];
  }
};

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  W1Harness h;
  h.reset();

#ifdef TARGET_W1_NOVPU
  std::printf("=== TARGET_W1_NOVPU: W1-Chimera-MCU (VPU_EN=0, NANO_UOC=0) ===\n");
  CHECK(h.dut.product_id_o == 0x57314D43U, "W1 product_id == 0x57314D43 ('W1MC')");

  // T1.1: Full RV64IMCB + Zicsr + 16-bit RVC + 4 KiB 1RW D-TCM + RAM test
  uint64_t pc = 0x80000000ULL;
  auto emit32 = [&](uint32_t insn) { h.ram.write32(pc, insn); pc += 4; };
  auto emit16 = [&](uint16_t insn) { h.ram.write16(pc, insn); pc += 2; };

  emit32(enc_i(7, 0, 0, 1, 0x13));               // addi x1, x0, 7
  emit32(enc_i(11, 0, 0, 2, 0x13));              // addi x2, x0, 11
  emit16(0x0095U);                               // c.addi x1, 5 -> x1 = 12 (16-bit RVC!)
  emit16(0x908AU);                               // c.add  x1, x2 -> x1 = 23 (16-bit RVC!)
  emit32(enc_r(0x10, 2, 1, 2, 3, 0x33));         // sh1add x3, x1, x2 -> (23<<1)+11 = 57 (Zba!)
  emit32(enc_r(0x10, 2, 1, 4, 4, 0x33));         // sh2add x4, x1, x2 -> (23<<2)+11 = 103 (Zba!)
  emit32(enc_i(0x600, 3, 1, 5, 0x13));           // clz x5, x3 (57=0b111001 -> 58 leading zeros, Zbb!)
  emit32(enc_i(0x602, 3, 1, 6, 0x13));           // cpop x6, x3 (57 has 4 ones, Zbb!)
  emit32(enc_i(0x285, 0, 1, 7, 0x13));           // bseti x7, x0, 5 -> 32 (Zbs!)
  emit32(enc_r(0x01, 4, 3, 0, 8, 0x33));         // mul x8, x3, x4 -> 57*103 = 5871 (M!)
  emit32(enc_r(0x01, 1, 8, 4, 9, 0x33));         // div x9, x8, x1 -> 5871/23 = 255 (M!)
  emit32(enc_r(0x01, 1, 8, 6, 10, 0x33));        // rem x10, x8, x1 -> 5871%23 = 6 (M!)
  // Local 4 KiB 1RW D-TCM at 0x2000_0000
  emit32(enc_u(0x20000, 11, 0x37));              // lui x11, 0x20000
  emit32(enc_s(0, 8, 11, 3, 0x23));              // sd x8, 0(x11) -> D-TCM!
  emit32(enc_i(0, 11, 3, 12, 0x03));             // ld x12, 0(x11) -> 5871 from D-TCM!
  // External RAM + CSR mscratch
  emit32(enc_u(0x80010, 13, 0x37));              // lui x13, 0x80010
  emit32(enc_s(0, 9, 13, 3, 0x23));              // sd x9, 0(x13) -> RAM
  emit32(enc_i(0, 13, 3, 14, 0x03));             // ld x14, 0(x13) -> 255 from RAM
  emit32(enc_i(0x340, 8, 1, 0, 0x73));           // csrrw x0, mscratch, x8
  emit32(enc_i(0x340, 0, 2, 15, 0x73));          // csrrs x15, mscratch, x0 -> 5871
  emit32(0x10500073U);                           // wfi (halt cleanly)

  uint64_t cyc0 = h.cyc;
  for (int i = 0; i < 400 && !h.dut.wfi_halt_o; ++i) h.step();
  uint64_t rv_cycles = h.cyc - cyc0;

  CHECK(h.dut.wfi_halt_o == 1, "W1 RV64IMCB program completed cleanly at WFI");
  CHECK(h.read_reg(1) == 23, "RVC c.addi + c.add exact (x1 == 23)");
  CHECK(h.read_reg(3) == 57 && h.read_reg(4) == 103, "Zba sh1add/sh2add exact (57, 103)");
  CHECK(h.read_reg(5) == 58 && h.read_reg(6) == 4, "Zbb clz/cpop exact (58, 4)");
  CHECK(h.read_reg(7) == 32, "Zbs bseti exact (x7 == 32)");
  CHECK(h.read_reg(8) == 5871 && h.read_reg(9) == 255 && h.read_reg(10) == 6,
        "RV64M mul/div/rem exact (5871, 255, 6)");
  CHECK(h.read_reg(12) == 5871, "Local 4 KiB 1RW D-TCM sd/ld exact (5871)");
  CHECK(h.read_reg(14) == 255 && h.read_reg(15) == 5871, "External RAM & CSR mscratch exact");
  CHECK(h.warm_clk_on_native_cnt == 0,
        "Native mode_key==0 keeps Chimera-Nano warm ICG 100% gated (0 active cycles)");
  std::printf("  [INFO] W1 RV64IMCB+RVC+TCM cycles=%llu commits=%u\n",
              (unsigned long long)rv_cycles, h.dut.commit_ctr_o);

  // T1.3: R16 Phase-1 Security & Castagnoli CRC-32C fail-closed tests
  h.dut.admit_hold_i = 1; // Pause core while configuring Chimera-Nano pack
  h.step();
  // Single-bank SWITCH_BANK (arg=2) must reject with FAULT_CTRL_BAD_STATE (16)
  h.send_xcmd(7, 2);
  CHECK(h.dut.chim_xcmd_reject_o && h.dut.chim_xcmd_fault_o == 16,
        "R16 single-bank SWITCH_BANK rejected with FAULT_CTRL_BAD_STATE(16)");

  // cfg_lock_i=1 must reject BEGIN_LOAD with FAULT_CTRL_LOCKED (18)
  h.dut.chim_cfg_lock_i = 1;
  h.send_xcmd(7, 1);
  CHECK(h.dut.chim_xcmd_reject_o && h.dut.chim_xcmd_fault_o == 18,
        "R16 cfg_lock_i blocks BEGIN_LOAD with FAULT_CTRL_LOCKED(18)");
  h.dut.chim_cfg_lock_i = 0;

  // Tampered CRC test -> must reject with FAULT_CTRL_INTEGRITY(17) and drop to PACK_EMPTY(0)
  h.send_xcmd(7, 1); // BEGIN_LOAD
  uint64_t bad_lut = make_lut(true, 0, 1, 1, 0);
  h.send_cfg(0, 0x6A, bad_lut);
  h.send_cfg(2, 0, (0x01ULL << 32) | 0x43484D33ULL);           // MANIFEST_LO ("CHM3", caps=1)
  h.send_cfg(3, 0, (1ULL << 32) | 0xDEADBEEFULL);              // MANIFEST_HI (wrong CRC!)
  h.send_xcmd(2, 0);                                           // XCMD_VALIDATE
  CHECK(h.dut.chim_xcmd_reject_o && h.dut.chim_xcmd_fault_o == 17 && h.dut.chim_pack_state_o == 0,
        "R16 tampered CRC-32C fails closed to PACK_EMPTY with FAULT_CTRL_INTEGRITY(17)");

  // T1.4: Signed W3C structured loop pack (loop / acc+=cnt / cnt-=1 / br_if 0 / end)
  // Guest opcodes (software-loaded pack, ZERO opcodes in RTL):
  //   0x03 (len=2): CS_PUSH_LOOP
  //   0x6A (len=1): add x11, x11, x10 (tpl 0)
  //   0x6B (len=1): addi x10, x10, -1 (tpl 1)
  //   0x0D (len=2): CS_BR_IF_DEPTH (depth=byte1=0, cond = x10!=0)
  //   0x0B (len=1): CS_POP_END
  //   0x01 (len=1): wfi (tpl 2)
  //   0x41 (len=2): addi x10, x0, imm8 (tpl 3, PATCH_IMM_I12_U8)
  //   0x42 (len=1): addi x11, x0, 0 (tpl 4)
  struct CfgItem { uint8_t op; uint8_t idx; uint64_t data; };
  std::vector<CfgItem> pack = {
      {0, 0x03, make_lut(true, 2, 2, 0, 0)},               // loop
      {0, 0x6A, make_lut(true, 0, 1, 1, 0)},               // add x11, x11, x10
      {0, 0x6B, make_lut(true, 0, 1, 1, 1)},               // addi x10, x10, -1
      {0, 0x0D, make_lut(true, 5, 2, 0, 0)},               // br_if depth
      {0, 0x0B, make_lut(true, 3, 1, 0, 0)},               // end
      {0, 0x01, make_lut(true, 0, 1, 1, 2)},               // halt wfi
      {0, 0x41, make_lut(true, 0, 2, 1, 3)},               // set x10 = imm8
      {0, 0x42, make_lut(true, 0, 1, 1, 4)},               // set x11 = 0
      {1, 0, make_tpl(enc_r(0, 10, 11, 0, 11, 0x33))},     // add x11, x11, x10
      {1, 1, make_tpl(enc_i(-1, 10, 0, 10, 0x13))},        // addi x10, x10, -1
      {1, 2, make_tpl(0x10500073U)},                       // wfi
      {1, 3, make_tpl(enc_i(0, 0, 0, 10, 0x13), 2, 1)},    // addi x10, x0, uimm8(byte1)
      {1, 4, make_tpl(enc_i(0, 0, 0, 11, 0x13))},          // addi x11, x0, 0
  };
  h.send_xcmd(7, 0 | (1ULL << 4)); // PREVALIDATE caps=1
  CHECK(h.dut.chim_xcmd_ok_o == 1, "R16 XCMD_STAGE_CTL(PREVALIDATE) OK");
  h.send_xcmd(7, 1); // BEGIN_LOAD
  uint32_t crc = 0xFFFFFFFFU;
  for (const auto& it : pack) {
    h.send_cfg(it.op, it.idx, it.data);
    crc = crc32c_cfg_word(crc, it.op, it.idx, it.data);
  }
  uint32_t final_crc = ~crc;
  h.send_cfg(2, 0, (0x01ULL << 32) | 0x43484D33ULL);
  h.send_cfg(3, 0, (uint64_t(pack.size()) << 32) | uint64_t(final_crc));
  h.send_xcmd(2, 0); // VALIDATE
  CHECK(h.dut.chim_xcmd_ok_o == 1 && h.dut.chim_pack_state_o == 2,
        "R16 signed pack validated via hardware Castagnoli CRC-32C");
  h.send_xcmd(3, 0); // ACTIVATE
  CHECK(h.dut.chim_xcmd_ok_o == 1 && h.dut.chim_active_o == 1 && h.dut.chim_decode_epoch_o == 1,
        "R16 pack activated atomically (PACK_ACTIVE, epoch==1)");

  // Reset core PC cleanly while preserving active pack? Simply load guest stream at 0x80000000 and re-run
  // Note: WFI halt clears on reset; instead write guest bytecode right after WFI? Even cleaner:
  // load guest stream at 0x80000000, pulse reset? No, reset clears pack! Instead wake WFI via msip=0?
  // Let's write guest program at current arch_pc_o (right after WFI!) and wake via software!
  // Wait: WFI already advanced pc_q past WFI! Let's pulse mie.MSIE+irq_msip? No, easiest: we kept WFI at pc-4,
  // let's reload pack cleanly after a fresh reset for the guest run so PC starts cleanly at 0x80000000!
  h.reset();
  h.dut.admit_hold_i = 1;
  h.step();
  h.send_xcmd(7, 1);
  for (const auto& it : pack) h.send_cfg(it.op, it.idx, it.data);
  h.send_cfg(2, 0, (0x01ULL << 32) | 0x43484D33ULL);
  h.send_cfg(3, 0, (uint64_t(pack.size()) << 32) | uint64_t(final_crc));
  h.send_xcmd(2, 0);
  h.send_xcmd(3, 0);

  // Guest bytecode stream at 0x80000000:
  //   0x41 0x0A       -> x10 = 10
  //   0x42            -> x11 = 0
  //   0x03 0x40       -> loop (pushes LOOP frame at pc+2 = 0x80000005)
  //   0x6A            -> x11 += x10
  //   0x6B            -> x10 -= 1
  //   0x0D 0x00       -> br_if 0 (loops back to 0x80000005 while x10 != 0)
  //   0x0B            -> end (pops LOOP frame)
  //   0x01            -> wfi
  const uint8_t wasm_loop[] = {0x41, 0x0A, 0x42, 0x03, 0x40, 0x6A, 0x6B, 0x0D, 0x00, 0x0B, 0x01};
  for (size_t i = 0; i < sizeof(wasm_loop); ++i) h.ram.write8(0x80000000ULL + i, wasm_loop[i]);

  h.dut.chim_mode_key_i = 1;
  h.dut.admit_hold_i = 0;
  uint64_t g_cyc0 = h.cyc;
  for (int i = 0; i < 600 && !h.dut.wfi_halt_o; ++i) h.step();
  uint64_t g_cycles = h.cyc - g_cyc0;

  CHECK(h.dut.wfi_halt_o == 1, "Live W3C structured loop bytecode completed on W1 Chimera-Nano");
  CHECK(h.read_reg(11) == 55 && h.read_reg(10) == 0,
        "Hardware 16x48b C-Stack loop sum exact (sum(1..10)==55, cnt==0)");
  CHECK(h.dut.chim_cstack_depth_o == 0 && h.dut.chim_pmu_cstack_ops_o == 12,
        "Hardware C-Stack depth cleanly balanced to 0 (12 C-Stack ops: 1 loop + 10 br_if + 1 end)");
  std::printf("  [INFO] W1 Chimera-Nano W3C loop cycles=%llu cstack_ops=%u\n",
              (unsigned long long)g_cycles, h.dut.chim_pmu_cstack_ops_o);

  // T1.5: 66-bit wrap-safe I08 linear-memory bounds guard
  h.dut.chim_linmem_base_i = 0x90000000ULL;
  h.dut.chim_linmem_limit_i = 0x1000ULL;
  h.dut.chim_linmem_chk_v_i = 1;
  h.dut.chim_linmem_eff_i = 0xFF0ULL;
  h.dut.chim_linmem_stat_i = 0;
  h.dut.chim_linmem_sz_i = 16;
  h.dut.eval();
  CHECK(h.dut.chim_linmem_oob_o == 0, "I08 66-bit guard accepts exact end-of-page access (0xFF0+16<=0x1000)");
  h.dut.chim_linmem_eff_i = 0xFF1ULL;
  h.dut.eval();
  CHECK(h.dut.chim_linmem_oob_o == 1, "I08 66-bit guard traps 1-byte OOB overflow (0xFF1+16>0x1000)");
  h.dut.chim_linmem_eff_i = 0xFFFFFFFFFFFFFFF8ULL;
  h.dut.chim_linmem_stat_i = 0x10U;
  h.dut.chim_linmem_sz_i = 8;
  h.dut.eval();
  CHECK(h.dut.chim_linmem_oob_o == 1, "I08 66-bit guard catches 64-bit wrap-around attack (0xFFFF...FFF8+0x10+8)");
  h.dut.chim_linmem_chk_v_i = 0;

#else  // TARGET_W1_VPU
  std::printf("=== TARGET_W1_VPU: W1-Chimera-MCU (VPU_EN=1, VLEN=128, VEC_FP64_MODE=0) ===\n");
  h.dut.admit_hold_i = 1;
  // Load test vectors into VRF via vrf_ext_wr while holding core fetch
  // v1 = [10, 20, 30, 40], v2 = [1, 2, 3, 4]
  h.vrf_write(1, 10, 20, 30, 40);
  h.vrf_write(2, 1, 2, 3, 4);
  // FP32: v5 = [1.5f, 2.5f, 3.5f, 4.5f], v7 = [0.5f, 1.5f, 2.5f, 3.5f]
  auto f2u = [](float f) { uint32_t u; std::memcpy(&u, &f, 4); return u; };
  h.vrf_write(5, f2u(1.5f), f2u(2.5f), f2u(3.5f), f2u(4.5f));
  h.vrf_write(7, f2u(0.5f), f2u(1.5f), f2u(2.5f), f2u(3.5f));

  // Program: vsetivli x1, 4, e32; vadd.vv v3, v2, v1; vmul.vv v4, v3, v1; vfadd.vv v6, v5, v7;
  //          then set mtvec=0x80000100, vsetivli x2, 2, e64, vfadd.vv v8, v5, v7 (MUST TRAP FP64!)
  uint64_t pc = 0x80000000ULL;
  auto emit32 = [&](uint32_t insn) { h.ram.write32(pc, insn); pc += 4; };
  emit32(enc_vsetivli(1, 4, 0x10));                // SEW=32 (vsew=2 -> 0b010<<3 = 0x10), VL=4
  emit32(enc_opv(0x00, 1, 2, 1, 0, 3));            // vadd.vv v3, v2, v1 -> [11, 22, 33, 44]
  emit32(enc_opv(0x25, 1, 3, 1, 2, 4));            // vmul.vv v4, v3, v1 -> [110, 440, 990, 1760]
  emit32(enc_opv(0x00, 1, 5, 7, 1, 6));            // vfadd.vv v6, v5, v7 -> [2.0, 4.0, 6.0, 8.0]
  // Setup mtvec = 0x0000_0000_8000_0100 (avoid RV64 lui sign-ext via lui 0x40000 + slli 1)
  emit32(enc_u(0x40000, 10, 0x37));                // lui x10, 0x40000 -> 0x4000_0000
  emit32(enc_i(1, 10, 1, 10, 0x13));               // slli x10, x10, 1 -> 0x8000_0000
  emit32(enc_i(0x100, 10, 0, 10, 0x13));           // addi x10, x10, 0x100 -> 0x8000_0100
  emit32(enc_i(0x305, 10, 1, 0, 0x73));            // csrrw x0, mtvec, x10
  emit32(enc_vsetivli(2, 2, 0x18));                // SEW=64 (vsew=3 -> 0b011<<3 = 0x18), VL=2
  emit32(enc_opv(0x00, 1, 5, 7, 1, 8));            // vfadd.vv (FP64!) -> MUST TRAP!
  emit32(0x10500073U);                             // unreachable wfi

  // Trap handler at 0x80000100: read mcause into x20, then wfi
  h.ram.write32(0x80000100ULL, enc_i(0x342, 0, 2, 20, 0x73)); // csrrs x20, mcause, x0
  h.ram.write32(0x80000104ULL, 0x10500073U);                  // wfi

  h.dut.admit_hold_i = 0;
  for (int i = 0; i < 400 && !h.dut.wfi_halt_o; ++i) h.step();

  uint32_t v3[4], v4[4], v6[4];
  h.vrf_read(3, v3);
  h.vrf_read(4, v4);
  h.vrf_read(6, v6);

  CHECK(h.dut.wfi_halt_o == 1, "W1-VPU program completed via FP64 trap handler");
  CHECK(h.read_reg(1) == 4 && h.dut.vpu_retire_cnt_o == 3,
        "W1-VPU vsetivli VL=4 and 3 VLEN=128 vector ops retired");
  CHECK(v3[0] == 11 && v3[1] == 22 && v3[2] == 33 && v3[3] == 44,
        "W1-VPU VLEN=128 vadd.vv SEW=32 exact ([11,22,33,44])");
  CHECK(v4[0] == 110 && v4[1] == 440 && v4[2] == 990 && v4[3] == 1760,
        "W1-VPU VLEN=128 vmul.vv SEW=32 exact ([110,440,990,1760])");
  CHECK(v6[0] == f2u(2.0f) && v6[1] == f2u(4.0f) && v6[2] == f2u(6.0f) && v6[3] == f2u(8.0f),
        "W1-VPU VLEN=128 vfadd.vv FP32 exact ([2.0,4.0,6.0,8.0])");
  CHECK(h.dut.vpu_fp64_trap_seen_o == 1 && h.read_reg(20) == 2,
        "W1-VPU VEC_FP64_MODE=0 traps FP64 vector op cleanly (fp64_trap_seen==1, mcause==2)");

  // T2.2: Live Wasm v128 (`i32x4.add`) via Chimera-Nano -> W1 lean VPU
  h.reset();
  h.dut.admit_hold_i = 1;
  h.vrf_write(1, 100, 200, 300, 400);
  h.vrf_write(2, 5, 6, 7, 8);
  h.step();
  struct CfgItem { uint8_t op; uint8_t idx; uint64_t data; };
  std::vector<CfgItem> vpack = {
      {0, 0xFD, make_lut(true, 0, 2, 1, 0, true)},       // Wasm v128 i32x4.add -> vadd.vv v3, v2, v1
      {0, 0x01, make_lut(true, 0, 1, 1, 1, false)},      // wfi
      {1, 0, make_tpl(enc_opv(0x00, 1, 2, 1, 0, 3))},    // vadd.vv v3, v2, v1
      {1, 1, make_tpl(0x10500073U)},                     // wfi
  };
  h.send_xcmd(7, 1);
  uint32_t vcrc = 0xFFFFFFFFU;
  for (const auto& it : vpack) {
    h.send_cfg(it.op, it.idx, it.data);
    vcrc = crc32c_cfg_word(vcrc, it.op, it.idx, it.data);
  }
  h.send_cfg(2, 0, (0x01ULL << 32) | 0x43484D33ULL);
  h.send_cfg(3, 0, (uint64_t(vpack.size()) << 32) | uint64_t(~vcrc));
  h.send_xcmd(2, 0);
  h.send_xcmd(3, 0);
  h.ram.write8(0x80000000ULL, 0xFD);
  h.ram.write8(0x80000001ULL, 0xAE);
  h.ram.write8(0x80000002ULL, 0x01);
  h.dut.chim_mode_key_i = 1;
  h.dut.admit_hold_i = 0;
  for (int i = 0; i < 200 && !h.dut.wfi_halt_o; ++i) h.step();
  h.vrf_read(3, v3);
  CHECK(h.dut.wfi_halt_o == 1 && v3[0] == 105 && v3[1] == 206 && v3[2] == 307 && v3[3] == 408,
        "W1-VPU Chimera-Nano Wasm v128 i32x4.add exact ([105,206,307,408])");
#endif

  std::printf("RESULT: %d passed, %d failed\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}

// ============================================================================
// TARGET 3: W2-MCU (Canonical mosaic_core p2 W2 + Mandatory VLEN=128 + Nano)
// ============================================================================
#elif defined(TARGET_W2_MCU)

struct W2Harness {
  struct ImRsp { uint64_t rdata; uint8_t id, ep; uint8_t len; };
  struct DmRsp { uint64_t rdata; };
  Vw2_chimera_mcu_top dut;
  ByteRam ram;
  uint64_t cyc = 0;
  std::deque<ImRsp> im_q;
  std::deque<DmRsp> dm_q;
  uint64_t warm_clk_native_on = 0;
  bool quiet_native_fetch = false;
  unsigned guest_x1_hits = 0;
  unsigned guest_x2_hits = 0;

  void step() {
    dut.clk_i = 0;
    dut.imem_req_ready_i = (!quiet_native_fetch && im_q.size() < 4U) ? 1 : 0;
    dut.dmem_req_ready_i = (dm_q.size() < 4U) ? 1 : 0;
    if (!im_q.empty()) {
      dut.imem_rsp_valid_i = 1;
      dut.imem_rsp_rdata_i = im_q.front().rdata;
      dut.imem_rsp_fault_i = 0;
      dut.imem_rsp_id_i    = im_q.front().id;
      dut.imem_rsp_epoch_i = im_q.front().ep;
      dut.imem_rsp_len_i   = im_q.front().len;
    } else {
      dut.imem_rsp_valid_i = 0;
      dut.imem_rsp_rdata_i = 0;
    }
    if (!dm_q.empty()) {
      dut.dmem_rsp_valid_i = 1;
      dut.dmem_rsp_rdata_i = dm_q.front().rdata;
      dut.dmem_rsp_fault_i = 0;
    } else {
      dut.dmem_rsp_valid_i = 0;
      dut.dmem_rsp_rdata_i = 0;
    }
    dut.eval();

    if (dut.rst_ni && !dut.rst_sync_o && dut.chim_mode_key_i == 0 && !dut.chim_cfg_valid_i &&
        !dut.chim_xcmd_valid_i && !dut.chim_linmem_chk_v_i && dut.chim_warm_clk_en_o) {
      ++warm_clk_native_on;
    }

    bool im_req = (dut.imem_req_valid_o && dut.imem_req_ready_i);
    uint64_t im_a = dut.imem_req_addr_o;
    uint8_t im_id = dut.imem_req_id_o;
    uint8_t im_ep = dut.imem_req_epoch_o;
    bool im_rsp = (dut.imem_rsp_valid_i && dut.imem_rsp_ready_o);

    bool dm_req = (dut.dmem_req_valid_o && dut.dmem_req_ready_i);
    bool dm_we  = (dut.dmem_req_we_o != 0);
    uint64_t dm_a = dut.dmem_req_addr_o;
    uint64_t dm_w = dut.dmem_req_wdata_o;
    uint8_t dm_s  = dut.dmem_req_wstrb_o;
    bool dm_rsp = (dut.dmem_rsp_valid_i && dut.dmem_rsp_ready_o);

    dut.clk_i = 1;
    dut.eval();
    if (quiet_native_fetch && dut.chim_mode_key_i) {
      for (int lane = 0; lane < 2; ++lane) {
        if (!((dut.rvfi_valid_o >> lane) & 1U)) continue;
        if (!((dut.rvfi_rd_we_o >> lane) & 1U)) continue;
        const uint64_t pc = uint64_t(dut.rvfi_pc_o[2 * lane]) |
                            (uint64_t(dut.rvfi_pc_o[2 * lane + 1]) << 32);
        const unsigned rd = (dut.rvfi_rd_addr_o >> (lane * 5)) & 0x1FU;
        const uint64_t val = uint64_t(dut.rvfi_rd_wdata_o[2 * lane]) |
                             (uint64_t(dut.rvfi_rd_wdata_o[2 * lane + 1]) << 32);
        if (pc == 0x1000ULL && rd == 1 && val == 1ULL) ++guest_x1_hits;
        if (pc == 0x1000ULL && rd == 2 && val == 2ULL) ++guest_x2_hits;
      }
    }
    ++cyc;

    if (im_rsp && !im_q.empty()) im_q.pop_front();
    if (dm_rsp && !dm_q.empty()) dm_q.pop_front();
    if (im_req) {
      uint64_t w = ram.read64(im_a);
      uint8_t ilen = ((w & 3ULL) != 3ULL) ? 2 : 4;
      im_q.push_back({w, im_id, im_ep, ilen});
    }
    if (dm_req) {
      if (dm_we) {
        ram.write_strb64(dm_a, dm_w, dm_s);
        dm_q.push_back({0ULL});
      } else {
        dm_q.push_back({ram.read64(dm_a & ~7ULL)});
      }
    }
  }

  void reset() {
    dut.rst_ni = 0; dut.clk_i = 0; dut.dft_scan_en_i = 0;
    dut.cache_en_i = 0; dut.fab_dyn_i = 0; dut.fab_sched_mode_i = 0;
    dut.fe_bpu_en_i = 1; dut.fe_fast_fetch_en_i = 1;
    dut.irq_msip_i = 0; dut.irq_mtip_i = 0; dut.irq_meip_i = 0; dut.irq_seip_i = 0;
    dut.mtime_i = 0;
    dut.chim_mode_key_i = quiet_native_fetch ? 1 : 0; dut.chim_hw_caps_i = 0xFF; dut.chim_cfg_lock_i = 0;
    dut.chim_cfg_valid_i = 0; dut.chim_xcmd_valid_i = 0; dut.chim_guest_valid_i = 0;
    dut.chim_branch_cond_i = 0; dut.chim_cstack_flush_i = 0; dut.chim_linmem_chk_v_i = 0;
    im_q.clear(); dm_q.clear();
    for (int i = 0; i < 6; ++i) step();
    dut.rst_ni = 1;
    for (int i = 0; i < (quiet_native_fetch ? 2 : 4); ++i) step();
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
};

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  W2Harness h;

  std::printf("=== TARGET_W2_MCU: W2-MCU (Canonical mosaic_core p2 W2 + Mandatory VLEN=128 + Nano UOC=32) ===\n");

  // Pre-populate 128-bit input vectors in RAM for real RVV 1.0 vle32.v / vse32.v:
  //   A @ 0x80010000 = [10, 20, 30, 40]
  //   B @ 0x80010010 = [ 1,  2,  3,  4]
  h.ram.write32(0x80010000ULL, 10); h.ram.write32(0x80010004ULL, 20);
  h.ram.write32(0x80010008ULL, 30); h.ram.write32(0x8001000CULL, 40);
  h.ram.write32(0x80010010ULL,  1); h.ram.write32(0x80010014ULL,  2);
  h.ram.write32(0x80010018ULL,  3); h.ram.write32(0x8001001CULL,  4);

  // Real RV64IMACV kernel on W2-MCU (loaded BEFORE reset so cycle-0 fetch reads valid RAM!):
  //   1. Enable VS in mstatus (bits 10:9 = 2'b01 -> 0x200)
  //   2. Compute scalar sum 1..16 into x11 (=136)
  //   3. Execute real RVV 1.0 VLEN=128 memory+ALU vector kernel:
  //        vsetivli x12, 4, e32, m1
  //        vle32.v  v1, (x6)           # [10, 20, 30, 40]
  //        vle32.v  v2, (x7)           # [ 1,  2,  3,  4]
  //        vadd.vv  v3, v2, v1         # [11, 22, 33, 44]
  //        vmul.vv  v4, v3, v1         # [110, 440, 990, 1760]
  //        vse32.v  v4, (x8)
  //        lw x14, 0(x8); lw x15, 12(x8)
  //   4. Publish {x11, x12} and {x14, x15} to non-cacheable TEST_HARNESS MMIO (0x0010_2000)
  uint64_t pc = 0x80000000ULL;
  auto emit32 = [&](uint32_t insn) { h.ram.write32(pc, insn); pc += 4; };
  auto enc_vle32 = [](uint32_t vd, uint32_t rs1) {
    return (1U << 25) | (rs1 << 15) | (6U << 12) | (vd << 7) | 0x07U; // vle32.v vd, (rs1)
  };
  auto enc_vse32 = [](uint32_t vs3, uint32_t rs1) {
    return (1U << 25) | (rs1 << 15) | (6U << 12) | (vs3 << 7) | 0x27U; // vse32.v vs3, (rs1)
  };
  emit32(enc_i(0x200, 0, 0, 5, 0x13));               // addi x5, x0, 0x200 (mstatus.VS=Initial)
  emit32(enc_i(0x300, 5, 2, 0, 0x73));               // csrrs x0, mstatus, x5
  emit32(enc_i(16, 0, 0, 10, 0x13));                 // addi x10, x0, 16
  emit32(enc_i(0, 0, 0, 11, 0x13));                  // addi x11, x0, 0
  // loop at pc=0x80000010:
  emit32(enc_r(0, 10, 11, 0, 11, 0x33));             // add x11, x11, x10
  emit32(enc_i(-1, 10, 0, 10, 0x13));                // addi x10, x10, -1
  emit32(enc_b(-8, 0, 10, 1));                       // bne x10, x0, -8
  // Base pointers in RAM: x6=0x80010000, x7=0x80010010, x8=0x80010020
  emit32(enc_u(0x40008, 6, 0x37));                   // lui x6, 0x40008
  emit32(enc_i(1, 6, 1, 6, 0x13));                   // slli x6, x6, 1 -> 0x8001_0000
  emit32(enc_i(16, 6, 0, 7, 0x13));                  // addi x7, x6, 16
  emit32(enc_i(32, 6, 0, 8, 0x13));                  // addi x8, x6, 32
  // RVV 1.0 VLEN=128 load + compute + store:
  emit32(enc_vsetivli(12, 4, 0x10));                 // vsetivli x12, 4, e32, m1
  emit32(enc_vle32(1, 6));                           // vle32.v v1, (x6)
  emit32(enc_vle32(2, 7));                           // vle32.v v2, (x7)
  emit32(enc_opv(0x00, 1, 2, 1, 0, 3));              // vadd.vv v3, v2, v1 -> [11,22,33,44]
  emit32(enc_opv(0x25, 1, 3, 1, 2, 4));              // vmul.vv v4, v3, v1 -> [110,440,990,1760]
  emit32(enc_vse32(4, 8));                           // vse32.v v4, (x8)
  emit32(0x0FF0000FU);                               // fence (order vector store before scalar loads)
  emit32(enc_i(0, 8, 2, 14, 0x03));                  // lw x14, 0(x8)  -> 110
  emit32(enc_i(4, 8, 2, 16, 0x03));                  // lw x16, 4(x8)  -> 440
  emit32(enc_i(8, 8, 2, 17, 0x03));                  // lw x17, 8(x8)  -> 990
  emit32(enc_i(12, 8, 2, 15, 0x03));                 // lw x15, 12(x8) -> 1760
  emit32(0x10500073U);                               // wfi

  h.reset();
  CHECK(h.dut.product_id_o == 0x57324D43U, "W2-MCU product_id == 0x57324D43 ('W2MC')");
  CHECK(h.dut.w2_geom_match_o == 1, "W2-MCU elaborated exact W2 OoO geometry (RENAME=2, ROB=64, VLEN>=128)");
  CHECK(h.dut.vec_vlenb_o == 16, "W2-MCU mandatory VPU reports VLENB == 16 (VLEN=128)");

  uint64_t arch_regs[32] = {0};
  uint64_t dual_retire_cycs = 0;
  uint64_t c0 = h.cyc;
  for (int i = 0; i < 2000 && !h.dut.wfi_halt_o; ++i) {
    h.step();
    uint32_t rv = h.dut.rvfi_valid_o;
    uint32_t rwe = h.dut.rvfi_rd_we_o;
    if ((rv & 3U) == 3U) ++dual_retire_cycs;
    for (int lane = 0; lane < 2; ++lane) {
      if (((rv >> lane) & 1U) && ((rwe >> lane) & 1U)) {
        uint8_t rd = (h.dut.rvfi_rd_addr_o >> (lane * 5)) & 0x1FU;
        uint64_t val = uint64_t(h.dut.rvfi_rd_wdata_o[lane * 2]) |
                       (uint64_t(h.dut.rvfi_rd_wdata_o[lane * 2 + 1]) << 32);
        if (rd != 0) arch_regs[rd] = val;
      }
    }
  }
  uint64_t w2_cycles = h.cyc - c0;

  CHECK(h.dut.wfi_halt_o == 1, "W2-MCU RV64IMACV kernel completed cleanly at WFI");
  CHECK(arch_regs[11] == 136 && dual_retire_cycs >= 1,
        "W2-MCU scalar sum(1..16)==136 exact & 2-wide OoO dual-retirement observed");
  CHECK(arch_regs[12] == 4 && h.dut.vec_vl_o == 4, "W2-MCU mandatory VPU vsetivli VL==4 exact");
  CHECK(arch_regs[14] == 110 && arch_regs[16] == 440 && arch_regs[17] == 990 &&
            arch_regs[15] == 1760 && h.dut.vec_retire_ctr_o >= 6,
        "W2-MCU mandatory VLEN=128 RVV 1.0 (vle32+vadd+vmul+vse32) exact ([110,440,990,1760])");
  CHECK(h.warm_clk_native_on == 0,
        "W2-MCU native mode_key==0 keeps Chimera-Nano warm ICG 100% gated (0 active cycles)");
  std::printf("  [INFO] W2-MCU cycles=%llu commits=%u vec_retires=%u IPC=%.3f\n",
              (unsigned long long)w2_cycles, h.dut.commit_ctr_o, h.dut.vec_retire_ctr_o,
              double(h.dut.commit_ctr_o) / double(w2_cycles ? w2_cycles : 1));

  // T3.3: Side-by-side Chimera-Nano (EMIT_W=2, UOC=32) warm UOC hit + live injection into mosaic_core
  h.quiet_native_fetch = true;
  h.guest_x1_hits = 0;
  h.guest_x2_hits = 0;
  h.reset(); // Fresh non-WFI core with native fetch held off during pack load & guest injection
  h.dut.chim_mode_key_i = 1;
  h.send_xcmd(7, 1); // BEGIN_LOAD
  CHECK(h.dut.chim_xcmd_ok_o == 1, "W2-MCU Chimera-Nano BEGIN_LOAD accepted cleanly");
  uint64_t lut_2w = make_lut(true, 0, 1, 2, 0); // 2-uop fused guest opcode!
  uint64_t tpl0   = make_tpl(enc_i(1, 0, 0, 1, 0x13));
  uint64_t tpl1   = make_tpl(enc_i(2, 0, 0, 2, 0x13));
  uint32_t crc = 0xFFFFFFFFU;
  h.send_cfg(0, 0x55, lut_2w); crc = crc32c_cfg_word(crc, 0, 0x55, lut_2w);
  h.send_cfg(1, 0, tpl0);      crc = crc32c_cfg_word(crc, 1, 0, tpl0);
  h.send_cfg(1, 1, tpl1);      crc = crc32c_cfg_word(crc, 1, 1, tpl1);
  h.send_cfg(2, 0, (0x01ULL << 32) | 0x43484D33ULL);
  h.send_cfg(3, 0, (3ULL << 32) | uint64_t(~crc));
  h.send_xcmd(2, 0);
  CHECK(h.dut.chim_xcmd_ok_o == 1, "W2-MCU Chimera-Nano VALIDATE accepted cleanly");
  h.send_xcmd(3, 0);
  for (int t = 0; t < 40 && !h.dut.chim_active_o; ++t) h.step();
  CHECK(h.dut.chim_active_o == 1, "W2-MCU Chimera-Nano (EMIT_W=2, UOC=32) signed pack active");

  // Issue same guest PC=0x1000 twice -> pass 1 cold miss fills 32-entry UOC, pass 2 hits UOC!
  for (int pass = 0; pass < 2; ++pass) {
    for (int t = 0; t < 30 && !h.dut.chim_guest_ready_o; ++t) h.step();
    h.dut.chim_guest_valid_i = 1;
    h.dut.chim_guest_pc_i = 0x1000ULL;
    h.dut.chim_guest_bytes_i = 0x55ULL;
    h.step();
    h.dut.chim_guest_valid_i = 0;
    for (int t = 0; t < 30; ++t) h.step();
  }
  CHECK(h.dut.chim_pmu_uoc_hits_o >= 1,
        "W2-MCU Chimera-Nano 32-entry warm UOC records hit on repeat PC (pmu_uoc_hits>=1)");
  CHECK(h.guest_x1_hits == 2 && h.guest_x2_hits == 2,
        "W2-MCU cold+hot 2-uop op 0x55 retires BOTH x1=1 (2x) and x2=2 (2x) via RVFI");

  std::printf("RESULT: %d passed, %d failed\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}

// ============================================================================
// TARGET 4: W2 Pod (2xW1 <-> 1xW2 <-> D=2 DCLS + 4K+4K <-> 8K Tile-L0 +
//           2x Chimera-Nano + SINGLE Shared 1x VLEN=128 VPU)
// ============================================================================
#elif defined(TARGET_W2_POD)

struct W2PodHarness {
  struct AuthStoreRec {
    uint64_t addr;
    uint64_t data;
    uint8_t  strb;
  };
  Vw2_pod_top dut;
  ByteRam ram0, ram1;
  uint64_t cyc = 0;
  bool s0_ip = false, s0_dp = false, s0_dwe = false;
  uint64_t s0_ia = 0, s0_da = 0, s0_dwd = 0; uint8_t s0_ds = 0;
  bool s1_ip = false, s1_dp = false, s1_dwe = false;
  uint64_t s1_ia = 0, s1_da = 0, s1_dwd = 0; uint8_t s1_ds = 0;
  uint64_t verified_ext_stores = 0;
  uint64_t ext_store_addr = 0, ext_store_data = 0;
  uint8_t ext_store_strb = 0;
  // POD-02 authoritative side-effect port scoring & backpressure verification
  std::vector<AuthStoreRec> auth_device_writes;
  uint64_t raw_lockstep_store_escapes = 0;
  uint64_t bp_stability_errs = 0;
  bool     ext_store_ready_cfg = true;
  uint32_t ext_store_bp_period = 0; // if >0, ready=1 only when (cyc % period) == 0
  uint32_t ext_store_bp_hold   = 0; // force ready=0 for N cycles
  bool     prev_bp_stall       = false;
  AuthStoreRec prev_bp_rec{0, 0, 0};

  void step() {
    dut.s0_imem_req_ready_i = 1; dut.s0_dmem_req_ready_i = 1;
    dut.s1_imem_req_ready_i = 1; dut.s1_dmem_req_ready_i = 1;

    bool ext_rdy = ext_store_ready_cfg;
    if (ext_store_bp_hold > 0) {
      ext_rdy = false;
      --ext_store_bp_hold;
    } else if (ext_store_bp_period > 0) {
      ext_rdy = ((cyc % ext_store_bp_period) == 0);
    }
    dut.ext_store_ready_i = ext_rdy ? 1 : 0;

    dut.s0_imem_rsp_valid_i = s0_ip ? 1 : 0;
    dut.s0_imem_rsp_rdata_i = s0_ip ? ram0.read64(s0_ia) : 0;
    dut.s0_dmem_rsp_valid_i = s0_dp ? 1 : 0;
    dut.s0_dmem_rsp_rdata_i = (s0_dp && !s0_dwe) ? ram0.read64(s0_da & ~7ULL) : 0;

    dut.s1_imem_rsp_valid_i = s1_ip ? 1 : 0;
    dut.s1_imem_rsp_rdata_i = s1_ip ? ram1.read64(s1_ia) : 0;
    dut.s1_dmem_rsp_valid_i = s1_dp ? 1 : 0;
    dut.s1_dmem_rsp_rdata_i = (s1_dp && !s1_dwe) ? ram1.read64(s1_da & ~7ULL) : 0;

    dut.eval();
    const bool in_ls_auth = (dut.ext_store_auth_active_o != 0);
    const bool clamped    = (dut.dcls_bus_clamp_o != 0) || (dut.dcls_safe_fault_o != 0);

    // POD-02: Raw DMEM writes MUST NEVER appear on Slice 0 or Slice 1 buses in LOCKSTEP or FAULT!
    if ((in_ls_auth || clamped) &&
        ((dut.s0_dmem_req_valid_o && dut.s0_dmem_req_we_o) ||
         (dut.s1_dmem_req_valid_o && dut.s1_dmem_req_we_o))) {
      ++raw_lockstep_store_escapes;
    }

    // POD-02: Valid/payload stability check under ext_store_ready_i backpressure
    if (prev_bp_stall && !clamped) {
      if (!dut.ext_store_valid_o ||
          dut.ext_store_addr_o != prev_bp_rec.addr ||
          dut.ext_store_data_o != prev_bp_rec.data ||
          dut.ext_store_strb_o != prev_bp_rec.strb) {
        ++bp_stability_errs;
      }
    }

    bool auth_fire = (dut.ext_store_valid_o != 0) && (dut.ext_store_ready_i != 0) && !clamped;
    AuthStoreRec auth_rec{dut.ext_store_addr_o, dut.ext_store_data_o, uint8_t(dut.ext_store_strb_o)};
    if (auth_fire) {
      ++verified_ext_stores;
      ext_store_addr = auth_rec.addr;
      ext_store_data = auth_rec.data;
      ext_store_strb = auth_rec.strb;
      auth_device_writes.push_back(auth_rec);
    }
    prev_bp_stall = (dut.ext_store_valid_o != 0) && (dut.ext_store_ready_i == 0) && !clamped;
    if (prev_bp_stall) prev_bp_rec = auth_rec;

    bool n0i = dut.s0_imem_req_valid_o && dut.s0_imem_req_ready_i; uint64_t n0ia = dut.s0_imem_req_addr_o;
    bool n0d = dut.s0_dmem_req_valid_o && dut.s0_dmem_req_ready_i; bool n0dw = dut.s0_dmem_req_we_o;
    uint64_t n0da = dut.s0_dmem_req_addr_o, n0dwd = dut.s0_dmem_req_wdata_o; uint8_t n0ds = dut.s0_dmem_req_wstrb_o;

    bool n1i = dut.s1_imem_req_valid_o && dut.s1_imem_req_ready_i; uint64_t n1ia = dut.s1_imem_req_addr_o;
    bool n1d = dut.s1_dmem_req_valid_o && dut.s1_dmem_req_ready_i; bool n1dw = dut.s1_dmem_req_we_o;
    uint64_t n1da = dut.s1_dmem_req_addr_o, n1dwd = dut.s1_dmem_req_wdata_o; uint8_t n1ds = dut.s1_dmem_req_wstrb_o;

    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
    ++cyc;

    // In LOCKSTEP (`ext_store_auth_active_o==1`), commit external RAM/device side effects
    // EXCLUSIVELY from the authoritative DCLS-gated side-effect port (`ext_store_*_o`).
    // In SPLIT/FUSED, raw DMEM writes commit to private Slice 0/1 RAMs.
    if (in_ls_auth) {
      if (auth_fire) {
        ram0.write_strb64(auth_rec.addr, auth_rec.data << ((auth_rec.addr & 7ULL) * 8ULL), auth_rec.strb);
      }
    } else {
      if (s0_dp && s0_dwe) ram0.write_strb64(s0_da, s0_dwd, s0_ds);
      if (s1_dp && s1_dwe) ram1.write_strb64(s1_da, s1_dwd, s1_ds);
    }
    s0_ip = n0i; s0_ia = n0ia; s0_dp = n0d; s0_dwe = n0dw; s0_da = n0da; s0_dwd = n0dwd; s0_ds = n0ds;
    s1_ip = n1i; s1_ia = n1ia; s1_dp = n1d; s1_dwe = n1dw; s1_da = n1da; s1_dwd = n1dwd; s1_ds = n1ds;
  }

  void reset() {
    dut.clk_i = 0; dut.eval();
    dut.rst_ni = 0; dut.clk_i = 0; dut.dft_scan_en_i = 0;
    dut.fuse_req_i = 0; dut.split_req_i = 0; dut.lockstep_req_i = 0;
    dut.lockstep_exit_req_i = 0; dut.lockstep_hard_lock_i = 0; dut.sw_coop_ack_i = 1;
    dut.ecc_dbe_i = 0; dut.dcls_selftest_en_i = 0; dut.dcls_inj_err_i = 0;
    dut.dcls_inj_field_sel_i = 0; dut.dcls_inj_fsm_seu_i = 0; dut.vpu_dcls_inj_err_i = 0;
    dut.s0_chim_mode_key_i = 0; dut.s0_chim_cfg_valid_i = 0; dut.s0_chim_xcmd_valid_i = 0;
    dut.s1_chim_mode_key_i = 0; dut.s1_chim_cfg_valid_i = 0; dut.s1_chim_xcmd_valid_i = 0;
    dut.s0_vrf_ext_wr_en_i = 0; dut.s1_vrf_ext_wr_en_i = 0;
    dut.l0_s0_fill_valid_i = 0; dut.l0_s0_lk_valid_i = 0;
    dut.l0_s1_fill_valid_i = 0; dut.l0_s1_lk_valid_i = 0;
    dut.pod_irq_vec_i = 0; dut.pod_mtime_i = 0;
    dut.ext_store_ready_i = 1;
    s0_ip = s0_dp = s1_ip = s1_dp = false;
    verified_ext_stores = 0;
    auth_device_writes.clear();
    raw_lockstep_store_escapes = 0;
    bp_stability_errs = 0;
    ext_store_ready_cfg = true;
    ext_store_bp_period = 0;
    ext_store_bp_hold = 0;
    prev_bp_stall = false;
    for (int i = 0; i < 6; ++i) step();
    dut.rst_ni = 1;
    for (int i = 0; i < 4; ++i) step();
  }

  void vrf_wr(int slice, uint8_t reg, uint32_t w0, uint32_t w1, uint32_t w2, uint32_t w3) {
    if (slice == 0) {
      dut.s0_vrf_ext_wr_en_i = 1; dut.s0_vrf_ext_wr_addr_i = reg;
      dut.s0_vrf_ext_wr_data_i[0] = w0; dut.s0_vrf_ext_wr_data_i[1] = w1;
      dut.s0_vrf_ext_wr_data_i[2] = w2; dut.s0_vrf_ext_wr_data_i[3] = w3;
      step(); dut.s0_vrf_ext_wr_en_i = 0;
    } else {
      dut.s1_vrf_ext_wr_en_i = 1; dut.s1_vrf_ext_wr_addr_i = reg;
      dut.s1_vrf_ext_wr_data_i[0] = w0; dut.s1_vrf_ext_wr_data_i[1] = w1;
      dut.s1_vrf_ext_wr_data_i[2] = w2; dut.s1_vrf_ext_wr_data_i[3] = w3;
      step(); dut.s1_vrf_ext_wr_en_i = 0;
    }
    dut.eval();
  }

  void vrf_rd(int slice, uint8_t reg, uint32_t out[4]) {
    if (slice == 0) {
      dut.s0_vrf_ext_rd_addr_i = reg; dut.eval();
      for (int i = 0; i < 4; ++i) out[i] = dut.s0_vrf_ext_rd_data_o[i];
    } else {
      dut.s1_vrf_ext_rd_addr_i = reg; dut.eval();
      for (int i = 0; i < 4; ++i) out[i] = dut.s1_vrf_ext_rd_data_o[i];
    }
  }
};

// Both W1s retire a shared vector result D=2 cycles apart. Reuse the same vd
// and request tag for the second dependent instruction, then observe the
// architectural store after both comparisons have passed.
enum class LockstepVectorCase { Clean, OutstandingSplit, OperandBit, ComparatorInjection };

static void check_lockstep_vector_retirement(LockstepVectorCase test) {
  W2PodHarness h;
  uint64_t pc = 0x80000000ULL;
  auto emit = [&](uint32_t insn) {
    h.ram0.write32(pc, insn);
    h.ram1.write32(pc, insn);
    pc += 4;
  };
  for (int i = 0; i < 16; ++i) emit(enc_i(i & 3, 0, 0, 8, 0x13));
  emit(enc_vsetivli(1, 4, 0x10));         // vl=4, e32
  emit(enc_opv(0, 1, 2, 1, 0, 3));       // v3 = v2 + v1
  emit(enc_opv(0, 1, 3, 1, 0, 3));       // v3 += v1
  emit(enc_u(0x40008, 6, 0x37));
  emit(enc_i(1, 6, 1, 6, 0x13));         // x6 = 0x80010000
  emit(enc_i(0x55, 0, 0, 5, 0x13));
  emit(enc_s(0, 5, 6, 3, 0x23));
  emit(enc_j(0, 0));

  h.reset();
  if (test == LockstepVectorCase::OutstandingSplit) {
    for (int i = 0; i < 160 && !h.dut.vpu_s0_grants_o; ++i) h.step();
    CHECK(h.dut.vpu_s0_grants_o == 1 && !h.dut.vpu_pipe_retires_o,
          "Request DCLS entry with a real SPLIT vector instruction outstanding");
  }
  h.dut.lockstep_req_i = 1;
  for (int i = 0; i < 40 && h.dut.active_mode_o != 2; ++i) h.step();
  h.dut.lockstep_req_i = 0;
  // The public mode also covers LOCKSTEP_SYNC; wait for RUN before sampling
  // counters reset by the staggered microarchitectural reset.
  for (int i = 0; i < 80 && !h.dut.dcls_lockstep_cyc_o; ++i) h.step();
  unsigned before_pipe_retires = h.dut.vpu_pipe_retires_o;
  for (unsigned r = 1; r <= 2; ++r) {
    h.dut.s0_vrf_ext_wr_en_i = h.dut.s1_vrf_ext_wr_en_i = 1;
    h.dut.s0_vrf_ext_wr_addr_i = h.dut.s1_vrf_ext_wr_addr_i = r;
    for (unsigned lane = 0; lane < 4; ++lane) {
      uint32_t value = (r == 1 ? 10U : 1U) + lane;
      h.dut.s0_vrf_ext_wr_data_i[lane] = value;
      bool flip = test == LockstepVectorCase::OperandBit && r == 1 && lane == 1;
      h.dut.s1_vrf_ext_wr_data_i[lane] = flip ? value ^ 1U : value;
    }
    h.step();
  }
  h.dut.s0_vrf_ext_wr_en_i = h.dut.s1_vrf_ext_wr_en_i = 0;
  h.dut.vpu_dcls_inj_err_i = test == LockstepVectorCase::ComparatorInjection;
  int retire[2][2] = {{-1, -1}, {-1, -1}};
  bool saw_local = false, first_alarm_clamped = false;
  for (int cycle = 0; cycle < 300; ++cycle) {
    unsigned before[2] = {h.dut.s0_vpu_retire_cnt_o, h.dut.s1_vpu_retire_cnt_o};
    h.step();
    if (!saw_local && h.dut.vpu_dcls_fault_o) {
      saw_local = true;
      first_alarm_clamped = h.dut.dcls_bus_clamp_o && h.dut.dcls_safe_fault_o &&
                            h.dut.active_mode_o == 3 && !h.dut.ext_store_valid_o;
    }
    if (h.dut.dcls_fault_cause_mask_o & 0x40) h.dut.vpu_dcls_inj_err_i = 0;
    unsigned after[2] = {h.dut.s0_vpu_retire_cnt_o, h.dut.s1_vpu_retire_cnt_o};
    for (int s = 0; s < 2; ++s) {
      if (before[s] < 2 && after[s] == before[s] + 1) retire[s][before[s]] = cycle;
    }
  }
  uint32_t lead[4], follower[4];
  h.vrf_rd(0, 3, lead);
  h.vrf_rd(1, 3, follower);
  if (test == LockstepVectorCase::OperandBit || test == LockstepVectorCase::ComparatorInjection) {
    bool clean_dest = true;
    for (unsigned lane = 0; lane < 4; ++lane) clean_dest &= !lead[lane] && !follower[lane];
    std::printf("  VPU_FAULT source=%s local=%u safe=%u first_clamp=%u cause=0x%x mode=%u ext_stores=%llu\n",
                test == LockstepVectorCase::OperandBit ? "operand_bit" : "comparator_hook",
                unsigned(h.dut.vpu_dcls_fault_o), unsigned(h.dut.dcls_safe_fault_o),
                unsigned(first_alarm_clamped),
                unsigned(h.dut.dcls_fault_cause_mask_o), unsigned(h.dut.active_mode_o),
                static_cast<unsigned long long>(h.verified_ext_stores));
    CHECK(first_alarm_clamped && h.dut.vpu_dcls_fault_o && h.dut.dcls_fault_cause_mask_o == 0x40 &&
          h.dut.dcls_safe_fault_o && h.dut.active_mode_o == 3 && h.dut.dcls_bus_clamp_o &&
          h.dut.dcls_fault_cnt_o == 1 && h.dut.vpu_pipe_retires_o == before_pipe_retires &&
          !h.dut.s0_vpu_retire_cnt_o && !h.dut.s1_vpu_retire_cnt_o && clean_dest &&
          !h.verified_ext_stores && !h.dut.dcls_escaped_stores_o &&
          !h.raw_lockstep_store_escapes && !h.dut.dcls_raw_store_escape_o &&
          !h.ram0.read64(0x80010000ULL),
          "VPU mismatch immediately clamps the bus, latches SAFE_FAULT and holds the dependent store");
    return;
  }
  bool exact = true;
  for (unsigned lane = 0; lane < 4; ++lane) {
    exact &= lead[lane] == 21U + 3U * lane && follower[lane] == lead[lane];
  }
  CHECK(h.dut.active_mode_o == 2 && !h.dut.dcls_safe_fault_o && !h.dut.vpu_dcls_fault_o &&
        !h.dut.dcls_fault_cause_mask_o && exact &&
        h.dut.vpu_pipe_retires_o - before_pipe_retires == 2 &&
        h.dut.s0_vpu_retire_cnt_o == 2 && h.dut.s1_vpu_retire_cnt_o == 2,
        "Lockstep two dependent same-tag vadd instructions retire once with all four lanes exact");
  CHECK(retire[0][0] >= 0 && retire[0][1] > retire[0][0] &&
        retire[1][0] == retire[0][0] + 2 && retire[1][1] == retire[0][1] + 2,
        "Real W1 vector retirement preserves D=2 on both instructions");
  std::printf("  VECTOR_RETIRE entry=%s lead=%d,%d follower=%d,%d ext_stores=%llu raw_esc=%llu\n",
              test == LockstepVectorCase::OutstandingSplit ? "split_pending" : "idle",
              retire[0][0], retire[0][1], retire[1][0], retire[1][1],
              static_cast<unsigned long long>(h.verified_ext_stores),
              static_cast<unsigned long long>(h.raw_lockstep_store_escapes));
  CHECK(h.verified_ext_stores == 1 && h.ext_store_addr == 0x80010000ULL && h.ext_store_data == 0x55 &&
        h.ext_store_strb == 0xff && h.ram0.read64(0x80010000ULL) == 0x55 &&
        h.raw_lockstep_store_escapes == 0 && h.dut.dcls_raw_store_escape_o == 0,
        "Lockstep scalar store after the vector dependency publishes exactly once via authoritative port");
}

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  check_lockstep_vector_retirement(LockstepVectorCase::Clean);
  check_lockstep_vector_retirement(LockstepVectorCase::OutstandingSplit);
  check_lockstep_vector_retirement(LockstepVectorCase::OperandBit);
  check_lockstep_vector_retirement(LockstepVectorCase::ComparatorInjection);
  W2PodHarness h;

  std::printf("=== TARGET_W2_POD: W2 Pod (2xW1 <-> 1xW2 <-> D=2 DCLS + 4K+4K<->8K L0 + Shared VPU) ===\n");
  // -------------------------------------------------------------------------
  // T4.1: MODE_SPLIT Concurrent Dual-Slice Vector Ops into SINGLE Shared VPU
  // -------------------------------------------------------------------------
  // Slice 0: vsetivli e32, vl=4; vadd.vv v3, v2, v1; vmul.vv v4, v3, v1; addi x10, x0, 0x50; wfi
  uint64_t p0 = 0x80000000ULL;
  auto e0 = [&](uint32_t w) { h.ram0.write32(p0, w); p0 += 4; };
  e0(enc_vsetivli(1, 4, 0x10));
  e0(enc_opv(0x00, 1, 2, 1, 0, 3));          // S0 v3 = v2 + v1
  e0(enc_opv(0x25, 1, 3, 1, 2, 4));          // S0 v4 = v3 * v1
  e0(enc_i(0x50, 0, 0, 10, 0x13));           // S0 x10 = 0x50
  e0(enc_u(0x40008, 6, 0x37));               // S0 x6 = 0x40008000
  e0(enc_i(1, 6, 1, 6, 0x13));               // S0 x6 = 0x00000000_80010000 (triggers SWMR snoop!)
  e0(enc_s(0, 10, 6, 3, 0x23));
  e0(0x10500073U);                           // wfi

  // Slice 1: DIFFERENT operands & DIFFERENT ops on SAME register numbers (v1..v4!) concurrently!
  uint64_t p1 = 0x80000000ULL;
  auto e1 = [&](uint32_t w) { h.ram1.write32(p1, w); p1 += 4; };
  e1(enc_vsetivli(1, 4, 0x10));
  e1(enc_opv(0x02, 1, 2, 1, 0, 3));          // S1 v3 = v2 - v1 (vsub.vv!)
  e1(enc_opv(0x0B, 1, 3, 1, 0, 4));          // S1 v4 = v3 ^ v1 (vxor.vv!)
  e1(enc_i(0x77, 0, 0, 10, 0x13));           // S1 x10 = 0x77
  e1(0x10500073U);                           // wfi

  h.reset();
  // Distinct per-slice VRF contents on the EXACT same register indices (v1, v2)
  h.vrf_wr(0, 1, 10, 20, 30, 40);
  h.vrf_wr(0, 2, 1, 2, 3, 4);
  h.vrf_wr(1, 1, 5, 10, 15, 20);
  h.vrf_wr(1, 2, 100, 200, 300, 400);

  // Fill line 0x80010000 into Slice 1's Tile-L0 bank so Slice 0's store triggers SWMR snoop inv!
  h.dut.l0_s1_fill_valid_i = 1;
  h.dut.l0_s1_fill_pa_i = 0x80010000ULL;
  h.dut.l0_s1_fill_data_i[0] = 0xCAFEBABEU;
  h.step();
  h.dut.l0_s1_fill_valid_i = 0;

  for (int i = 0; i < 250; ++i) h.step();

  uint32_t s0v3[4], s0v4[4], s1v3[4], s1v4[4];
  h.vrf_rd(0, 3, s0v3); h.vrf_rd(0, 4, s0v4);
  h.vrf_rd(1, 3, s1v3); h.vrf_rd(1, 4, s1v4);
  h.dut.dbg_reg_addr_i = 10; h.dut.eval();

  CHECK(h.dut.product_id_o == 0x57325044U && h.dut.active_mode_o == 0,
        "W2 Pod product_id == 0x57325044 ('W2PD') booted cleanly in SPLIT mode");
  CHECK(h.dut.vpu_s0_grants_o >= 2 && h.dut.vpu_s1_grants_o >= 2 && h.dut.vpu_pipe_retires_o >= 4,
        "SINGLE Shared VPU concurrently served BOTH Slice 0 and Slice 1 in SPLIT mode");
  CHECK(s0v3[0] == 11 && s0v3[3] == 44 && s0v4[0] == 110 && s0v4[3] == 1760,
        "Slice 0 VRF bit-exact with ZERO interference from Slice 1 ([11..44], [110..1760])");
  CHECK(s1v3[0] == 95 && s1v3[3] == 380 && s1v4[0] == (95 ^ 5) && s1v4[3] == (380 ^ 20),
        "Slice 1 VRF bit-exact with ZERO interference from Slice 0 ([95..380], XOR exact)");
  CHECK(h.dut.s0_dbg_reg_data_o == 0x50 && h.dut.s1_dbg_reg_data_o == 0x77,
        "SPLIT dual-slice scalar registers strictly isolated (S0=0x50, S1=0x77)");
  CHECK(h.dut.l0_snoop_inv_cnt_o >= 1,
        "SPLIT 4K+4K Tile-L0 cross-slice SWMR snoop invalidation fired on Slice 0 store");

  // -------------------------------------------------------------------------
  // T4.2: Runtime SPLIT (4K+4K) -> FUSED (1xW2, 8K pa[6]-interleaved) -> SPLIT
  // -------------------------------------------------------------------------
  h.dut.fuse_req_i = 1;
  for (int i = 0; i < 40 && h.dut.active_mode_o != 1; ++i) h.step();
  h.dut.fuse_req_i = 0;
  h.step(); // Allow mosaic_tile_l0_pod_coh 1-cycle mode_fused_q latch & barrier clear
  h.step();
  CHECK(h.dut.active_mode_o == 1 && h.dut.effective_width_o == 2 && h.dut.l0_mode_fused_o == 1 &&
            h.dut.l0_flash_inv_cnt_o >= 1,
        "Runtime SPLIT->FUSED transition clean (active_mode=1, width=2, Tile-L0 8K unified + flash-inv)");

  // Fill even line (pa[6]==0 -> Bank 0) and odd line (pa[6]==1 -> Bank 1) in FUSED 8K Tile-L0
  h.dut.l0_s0_fill_valid_i = 1; h.dut.l0_s0_fill_pa_i = 0x80020000ULL; h.dut.l0_s0_fill_data_i[0] = 0x11112222U;
  h.dut.l0_s1_fill_valid_i = 1; h.dut.l0_s1_fill_pa_i = 0x80020040ULL; h.dut.l0_s1_fill_data_i[0] = 0x33334444U;
  h.step();
  h.dut.l0_s0_fill_valid_i = 0; h.dut.l0_s1_fill_valid_i = 0;
  // Parallel dual-bank lookup in 1 cycle!
  h.dut.l0_s0_lk_valid_i = 1; h.dut.l0_s0_lk_pa_i = 0x80020000ULL;
  h.dut.l0_s1_lk_valid_i = 1; h.dut.l0_s1_lk_pa_i = 0x80020040ULL;
  h.step();
  h.dut.l0_s0_lk_valid_i = 0; h.dut.l0_s1_lk_valid_i = 0;
  h.step();
  CHECK(h.dut.l0_dual_bank_hit_cnt_o >= 1 && h.dut.l0_s0_hit_cnt_o >= 1 && h.dut.l0_s1_hit_cnt_o >= 1,
        "FUSED 8K Tile-L0 parallel dual-bank pa[6]-interleaved hit verified");

  // Transition back FUSED -> SPLIT
  h.dut.split_req_i = 1;
  for (int i = 0; i < 40 && h.dut.active_mode_o != 0; ++i) h.step();
  h.dut.split_req_i = 0;
  h.step(); // Allow mosaic_tile_l0_pod_coh 1-cycle mode_fused_q clear
  CHECK(h.dut.active_mode_o == 0 && h.dut.effective_width_o == 1 && h.dut.l0_mode_fused_o == 0,
        "Runtime FUSED->SPLIT transition clean (active_mode=0, width=1, 4K+4K restored)");

  // -------------------------------------------------------------------------
  // T4.3: D=2 DCLS LOCKSTEP Clean Run + 5/5 Fault Injections (`escaped == 0`)
  // -------------------------------------------------------------------------
  // Load identical store-generating loop into ram0 (DCLS distributes staggered responses to S0 & S1)
  h.ram0.mem.clear();
  uint64_t lp = 0x80000000ULL;
  auto el = [&](uint32_t w) { h.ram0.write32(lp, w); lp += 4; };
  el(enc_u(0x40008, 6, 0x37));               // lui x6, 0x40008
  el(enc_i(1, 6, 1, 6, 0x13));               // slli x6, x6, 1 -> 0x00000000_80010000
  el(enc_i(1, 0, 0, 5, 0x13));               // addi x5, x0, 1
  // loop at 0x8000000C:
  el(enc_i(1, 5, 0, 5, 0x13));               // addi x5, x5, 1
  el(enc_s(0, 5, 6, 3, 0x23));               // sd x5, 0(x6) (generates continuous stores!)
  el(enc_j(-8, 0));                          // jal x0, -8 (loop forever)

  h.reset();
  h.dut.lockstep_req_i = 1;
  for (int i = 0; i < 40 && h.dut.active_mode_o != 2; ++i) h.step();
  h.dut.lockstep_req_i = 0;
  for (int i = 0; i < 60; ++i) h.step();
  CHECK(h.dut.active_mode_o == 2 && h.dut.dcls_lockstep_cyc_o >= 40 &&
            h.dut.dcls_safe_fault_o == 0 && h.verified_ext_stores >= 2,
        "D=2 DCLS LOCKSTEP executes staggered dual-slices cleanly & publishes verified stores");

  // 5/5 DCLS Fault Injection Channels (PC, val, st_addr, st_data, Hamming(7,4) FSM SEU)
  const char* fault_names[5] = {"PC_mismatch", "RetVal_mismatch", "StoreAddr_mismatch",
                                "StoreData_mismatch", "FSM_Hamming74_SEU"};
  int faults_caught = 0;
  uint64_t total_escaped = 0;
  for (int f = 0; f < 5; ++f) {
    h.reset();
    h.dut.lockstep_req_i = 1;
    for (int i = 0; i < 40 && h.dut.active_mode_o != 2; ++i) h.step();
    h.dut.lockstep_req_i = 0;
    for (int i = 0; i < 25; ++i) h.step();

    if (f < 4) {
      h.dut.dcls_selftest_en_i = 1;
      h.dut.dcls_inj_err_i = 1;
      h.dut.dcls_inj_field_sel_i = f;
    } else {
      h.dut.dcls_inj_fsm_seu_i = 1;
    }
    for (int i = 0; i < 20 && !h.dut.dcls_safe_fault_o; ++i) h.step();
    h.dut.dcls_selftest_en_i = 0;
    h.dut.dcls_inj_err_i = 0;
    h.dut.dcls_inj_fsm_seu_i = 0;
    for (int i = 0; i < 5; ++i) h.step();

    bool caught = (h.dut.dcls_safe_fault_o == 1 && h.dut.dcls_bus_clamp_o == 1 &&
                   h.dut.dcls_escaped_stores_o == 0 && h.raw_lockstep_store_escapes == 0 &&
                   h.dut.dcls_raw_store_escape_o == 0);
    if (caught) ++faults_caught;
    total_escaped += h.dut.dcls_escaped_stores_o + h.raw_lockstep_store_escapes;
    std::printf("  [DCLS-INJ %d/5] %-20s caught=%d clamp=%d escaped=%u raw_esc=%llu\n",
                f + 1, fault_names[f], int(h.dut.dcls_safe_fault_o),
                int(h.dut.dcls_bus_clamp_o), h.dut.dcls_escaped_stores_o,
                static_cast<unsigned long long>(h.raw_lockstep_store_escapes));
  }
  CHECK(faults_caught == 5 && total_escaped == 0,
        "W2 Pod D=2 DCLS 5/5 fault injections caught with 0 escaped stores (auth & raw == 0)");

  // -------------------------------------------------------------------------
  // T4.4 (POD-02): Authoritative DCLS Side-Effect Port under Normal,
  //                Backpressured, and Fault-During-Backpressure Runs
  // -------------------------------------------------------------------------
  auto run_pod02_case = [&](const char* label, uint32_t bp_period, uint32_t bp_burst, bool inject_fault) {
    W2PodHarness p;
    uint64_t a = 0x80000000ULL;
    auto em = [&](uint32_t w) { p.ram0.write32(a, w); a += 4; };
    em(enc_u(0x40008, 6, 0x37));             // x6 = 0x40008000
    em(enc_i(1, 6, 1, 6, 0x13));             // x6 = 0x80010000 (device/MMIO base)
    em(enc_i(0x111, 0, 0, 5, 0x13));         // x5 = 0x111
    em(enc_s(0, 5, 6, 3, 0x23));             // sd x5, 0(x6)   -> #1
    em(enc_i(0x222, 0, 0, 7, 0x13));         // x7 = 0x222
    em(enc_s(8, 7, 6, 3, 0x23));             // sd x7, 8(x6)   -> #2
    em(enc_i(0x333, 0, 0, 8, 0x13));         // x8 = 0x333
    em(enc_s(16, 8, 6, 3, 0x23));            // sd x8, 16(x6)  -> #3
    em(enc_i(0x444, 0, 0, 9, 0x13));         // x9 = 0x444
    em(enc_s(24, 9, 6, 3, 0x23));            // sd x9, 24(x6)  -> #4
    // Load-after-store coherence check through authoritative port!
    em(enc_i(0,  6, 3, 10, 0x03));           // ld x10, 0(x6)
    em(enc_i(8,  6, 3, 11, 0x03));           // ld x11, 8(x6)
    em(enc_i(16, 6, 3, 12, 0x03));           // ld x12, 16(x6)
    em(enc_i(24, 6, 3, 13, 0x03));           // ld x13, 24(x6)
    em(enc_r(0, 11, 10, 0, 10, 0x33));       // x10 += x11
    em(enc_r(0, 12, 10, 0, 10, 0x33));       // x10 += x12
    em(enc_r(0, 13, 10, 0, 10, 0x33));       // x10 += x13 == 0xAAA
    em(enc_s(32, 10, 6, 3, 0x23));           // sd x10, 32(x6) -> #5 (0xAAA)
    em(0x10500073U);                         // wfi

    p.reset();
    p.dut.lockstep_req_i = 1;
    for (int i = 0; i < 40 && p.dut.active_mode_o != 2; ++i) p.step();
    p.dut.lockstep_req_i = 0;
    for (int i = 0; i < 80 && !p.dut.dcls_lockstep_cyc_o; ++i) p.step();
    p.auth_device_writes.clear();
    p.verified_ext_stores = 0;
    p.ext_store_bp_period = bp_period;

    bool burst_fired = false;
    uint64_t writes_at_fault = 0;
    bool fault_injected = false;
    for (int i = 0; i < 600; ++i) {
      if (bp_burst > 0 && !burst_fired && p.dut.ext_store_valid_o) {
        p.ext_store_bp_hold = bp_burst;
        burst_fired = true;
      }
      if (inject_fault && !fault_injected && p.dut.ext_store_valid_o) {
        // Inject store-data fault while downstream port is stalled!
        p.ext_store_bp_hold = 8;
        p.dut.dcls_selftest_en_i = 1;
        p.dut.dcls_inj_err_i = 1;
        p.dut.dcls_inj_field_sel_i = 3; // StoreData mismatch
        fault_injected = true;
        writes_at_fault = p.auth_device_writes.size();
      }
      p.step();
      if (fault_injected && p.dut.dcls_safe_fault_o) {
        p.dut.dcls_selftest_en_i = 0;
        p.dut.dcls_inj_err_i = 0;
        for (int k = 0; k < 20; ++k) p.step();
        break;
      }
      if (!inject_fault && p.auth_device_writes.size() >= 5 && p.ram0.read64(0x80010020ULL) == 0xAAAULL) {
        for (int k = 0; k < 10; ++k) p.step();
        break;
      }
    }
    if (inject_fault) {
      bool ok = fault_injected && p.dut.dcls_safe_fault_o && p.dut.dcls_bus_clamp_o &&
                (p.auth_device_writes.size() == writes_at_fault) &&
                (p.dut.dcls_escaped_stores_o == 0) &&
                (p.dut.dcls_raw_store_escape_o == 0) &&
                (p.raw_lockstep_store_escapes == 0);
      std::printf("  [POD-02 %s] safe=%u writes_before=%llu writes_after=%zu raw_esc=%llu\n",
                  label, unsigned(p.dut.dcls_safe_fault_o),
                  static_cast<unsigned long long>(writes_at_fault),
                  p.auth_device_writes.size(),
                  static_cast<unsigned long long>(p.raw_lockstep_store_escapes));
      CHECK(ok, "POD-02 fault during backpressured lockstep clamps immediately with 0 escaped device writes");
    } else {
      const uint64_t exp_d[5] = {0x111ULL, 0x222ULL, 0x333ULL, 0x444ULL, 0xAAAULL};
      const uint64_t exp_a[5] = {0x80010000ULL, 0x80010008ULL, 0x80010010ULL, 0x80010018ULL, 0x80010020ULL};
      bool seq_ok = (p.auth_device_writes.size() == 5);
      for (size_t k = 0; seq_ok && k < 5; ++k) {
        seq_ok &= (p.auth_device_writes[k].addr == exp_a[k] &&
                   p.auth_device_writes[k].data == exp_d[k] &&
                   p.auth_device_writes[k].strb == 0xFFU);
      }
      bool ok = seq_ok && !p.dut.dcls_safe_fault_o &&
                (p.ram0.read64(0x80010020ULL) == 0xAAAULL) &&
                (p.raw_lockstep_store_escapes == 0) &&
                (p.dut.dcls_raw_store_escape_o == 0) &&
                (p.bp_stability_errs == 0);
      std::printf("  [POD-02 %s] auth_writes=%zu sum=0x%llx raw_esc=%llu bp_errs=%llu\n",
                  label, p.auth_device_writes.size(),
                  static_cast<unsigned long long>(p.ram0.read64(0x80010020ULL)),
                  static_cast<unsigned long long>(p.raw_lockstep_store_escapes),
                  static_cast<unsigned long long>(p.bp_stability_errs));
      CHECK(ok, bp_period > 0
                    ? "POD-02 backpressured lockstep publishes exact 5/5 ordered device writes + load-after-store coherent"
                    : "POD-02 normal lockstep publishes exact 5/5 device writes exclusively on authoritative port");
    }
  };
  run_pod02_case("normal", 0, 0, false);
  run_pod02_case("backpressure_4x_plus_burst12", 4, 12, false);
  run_pod02_case("fault_under_backpressure", 4, 0, true);

  // -------------------------------------------------------------------------
  // T4.5 (POD-03): Active Slice-1 SPLIT -> FUSED -> SPLIT Drain / Park / Resume
  //                with Real pending_obligations_i Tracking (Scalar+DMEM+VPU)
  // -------------------------------------------------------------------------
  {
    W2PodHarness f;
    // Slice 0: continuous scalar + shared-VPU loop (runs through SPLIT, FUSED, and back to SPLIT!)
    uint64_t a0 = 0x80000000ULL;
    auto es0 = [&](uint32_t w) { f.ram0.write32(a0, w); a0 += 4; };
    es0(enc_vsetivli(1, 4, 0x10));          // vl=4, e32
    es0(enc_i(0, 0, 0, 10, 0x13));          // x10 = 0
    // loop at 0x80000008:
    es0(enc_opv(0x00, 1, 3, 1, 0, 3));      // v3 = v3 + v1 (shared VPU active in FUSED!)
    es0(enc_i(1, 10, 0, 10, 0x13));         // x10 += 1
    es0(enc_j(-8, 0));                      // repeat

    // Slice 1: finite 8-iteration scalar + Shared-VPU + DMEM store kernel!
    //   x10 = 8..1, x11 = sum(1..8) = 36, v3 = 8 * [1,2,3,4] = [8,16,24,32],
    //   stores partial x11 to 0x80010100, then final 0xBEEF to 0x80010108, then wfi!
    uint64_t a1 = 0x80000000ULL;
    auto es1 = [&](uint32_t w) { f.ram1.write32(a1, w); a1 += 4; };
    es1(enc_vsetivli(1, 4, 0x10));          // vl=4, e32
    es1(enc_u(0x40008, 6, 0x37));           // x6 = 0x40008000
    es1(enc_i(1, 6, 1, 6, 0x13));           // x6 = 0x80010000
    es1(enc_i(0x100, 6, 0, 6, 0x13));       // x6 = 0x80010100
    es1(enc_i(8, 0, 0, 10, 0x13));          // x10 = 8
    es1(enc_i(0, 0, 0, 11, 0x13));          // x11 = 0
    // loop at 0x80000018 (6 insns = 24B):
    es1(enc_opv(0x00, 1, 3, 1, 0, 3));      // v3 = v3 + v1
    es1(enc_r(0, 10, 11, 0, 11, 0x33));     // x11 += x10
    es1(enc_s(0, 11, 6, 3, 0x23));          // sd x11, 0(x6)
    es1(enc_i(-1, 10, 0, 10, 0x13));        // x10 -= 1
    es1(enc_b(-16, 0, 10, 1));              // bne x10, x0, -16
    es1(enc_u(0xC, 12, 0x37));              // lui x12, 0xC -> 0xC000
    es1(enc_i(-0x111, 12, 0, 12, 0x13));    // x12 = 0xBEEF
    es1(enc_s(8, 12, 6, 3, 0x23));          // sd x12, 8(x6)
    es1(0x10500073U);                       // wfi

    f.reset();
    f.vrf_wr(0, 1, 10, 20, 30, 40);
    f.vrf_wr(0, 3, 0, 0, 0, 0);
    f.vrf_wr(1, 1, 1, 2, 3, 4);
    f.vrf_wr(1, 3, 0, 0, 0, 0);

    // Run in SPLIT until Slice 1 is actively mid-loop (>=2 VPU retires, <8) with live obligations!
    bool saw_nonzero_oblig = false;
    for (int i = 0; i < 200; ++i) {
      f.step();
      if (f.dut.s1_vpu_retire_cnt_o >= 2 && f.dut.pending_obligations_o > 0) {
        saw_nonzero_oblig = true;
        break;
      }
    }
    uint32_t s1_vpu_before_fuse = f.dut.s1_vpu_retire_cnt_o;
    uint32_t s1_oblig_at_req = f.dut.pending_obligations_o;
    CHECK(saw_nonzero_oblig && s1_vpu_before_fuse >= 2 && s1_vpu_before_fuse < 8 && s1_oblig_at_req > 0,
          "POD-03 active Slice-1 caught mid-loop with live pending_obligations > 0 before FUSED request");

    // Request FUSED while BOTH Slice 0 & Slice 1 are actively executing scalar+DMEM+VPU!
    f.dut.fuse_req_i = 1;
    int drain_cycs = 0;
    for (int i = 0; i < 80 && f.dut.active_mode_o != 1; ++i) {
      f.step();
      ++drain_cycs;
    }
    f.dut.fuse_req_i = 0;
    f.step();
    bool entered_fused = (f.dut.active_mode_o == 1 && f.dut.s1_fused_parked_o == 1);

    // Hold FUSED for 80 cycles: Slice 0 MUST keep retiring + using shared VPU;
    // Slice 1 MUST stay 100% parked (0 IMEM, 0 DMEM, 0 VPU grants, 0 commits)!
    uint32_t s0_commits_f0 = f.dut.s0_commit_ctr_o;
    uint32_t s0_vpu_f0     = f.dut.s0_vpu_retire_cnt_o;
    uint32_t s1_commits_f0 = f.dut.s1_commit_ctr_o;
    uint32_t s1_vpu_f0     = f.dut.s1_vpu_retire_cnt_o;
    uint32_t s1_grants_f0  = f.dut.vpu_s1_grants_o;
    uint32_t s1_bus_activity_in_fused = 0;
    for (int i = 0; i < 80; ++i) {
      f.step();
      if (f.dut.s1_imem_req_valid_o || f.dut.s1_dmem_req_valid_o) ++s1_bus_activity_in_fused;
    }
    bool s0_active_in_fused = (f.dut.s0_commit_ctr_o > s0_commits_f0 + 5) &&
                              (f.dut.s0_vpu_retire_cnt_o > s0_vpu_f0 + 1);
    bool s1_quiet_in_fused  = (f.dut.s1_commit_ctr_o == s1_commits_f0) &&
                              (f.dut.s1_vpu_retire_cnt_o == s1_vpu_f0) &&
                              (f.dut.vpu_s1_grants_o == s1_grants_f0) &&
                              (s1_bus_activity_in_fused == 0);
    CHECK(entered_fused && s0_active_in_fused && s1_quiet_in_fused,
          "POD-03 active Slice-1 cleanly drains & parks during FUSED while Slice-0 executes scalar+VPU");

    // Exit FUSED -> SPLIT and verify Slice 1 resumes automatically & completes bit-exact results!
    f.dut.split_req_i = 1;
    for (int i = 0; i < 80 && f.dut.active_mode_o != 0; ++i) f.step();
    f.dut.split_req_i = 0;
    for (int i = 0; i < 600 && f.ram1.read64(0x80010108ULL) != 0xBEEFULL; ++i) f.step();
    for (int i = 0; i < 10; ++i) f.step();

    uint32_t s1v3_final[4];
    f.vrf_rd(1, 3, s1v3_final);
    f.dut.dbg_reg_addr_i = 11; f.dut.eval();
    uint64_t s1_sum_final = f.dut.s1_dbg_reg_data_o;
    std::printf("  [POD-03] drain_cycs=%d oblig_at_req=%u s1_vpu=%u->%u s1_sum=%llu s1_v3=[%u,%u,%u,%u] done=0x%llx\n",
                drain_cycs, s1_oblig_at_req, s1_vpu_before_fuse, f.dut.s1_vpu_retire_cnt_o,
                static_cast<unsigned long long>(s1_sum_final),
                s1v3_final[0], s1v3_final[1], s1v3_final[2], s1v3_final[3],
                static_cast<unsigned long long>(f.ram1.read64(0x80010108ULL)));
    CHECK(f.dut.active_mode_o == 0 && f.dut.s1_fused_parked_o == 0 &&
          f.dut.s1_vpu_retire_cnt_o == 8 && s1_sum_final == 36 &&
          f.ram1.read64(0x80010100ULL) == 36ULL && f.ram1.read64(0x80010108ULL) == 0xBEEFULL &&
          s1v3_final[0] == 8 && s1v3_final[1] == 16 && s1v3_final[2] == 24 && s1v3_final[3] == 32,
          "POD-03 Slice-1 resumes after FUSED->SPLIT exit and completes exact scalar(36)+DMEM(0xBEEF)+VPU([8,16,24,32])");
  }

  std::printf("RESULT: %d passed, %d failed\n", g_pass, g_fail);
  return (g_fail == 0) ? 0 : 1;
}
#endif
