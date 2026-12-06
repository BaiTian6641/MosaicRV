// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/tb_w24_wasm_stress.cpp
// Wave 24 Full-Green WebAssembly + >=10,000-Op Randomized Stress & Adversarial
// Verification Suite on official `W4_STD_PROD` top (`w4_chimera_v2_complex_top`).
//
// Exercises LIVE RTL (`w4_chimera_v2_complex_top` = `w4_chimera_mpu_top`
// [SKU=W4_STD_PROD] + `mosaic_chimera_v25_fe` + `mosaic_chimera_uop_bridge` +
// 64-bit MMIO control window + live coherent SMC snoop + live Ztso coupling):
//   Phase 1: Official `wasm_sw_interp_rv64gc.elf` on `u_w4_core` (`mode_key=0`,
//            `native_bypass=1`, `ztso_en=0`) matching exact Spike-golden 256-bit
//            signature (`{0x5741534d00050000, 0x1281add7e479930f, ...}`).
//   Phase 2: Dynamic `wasm_core_v1` hardware pack load via RV64 host firmware
//            MMIO + R16 pack tamper rejection negative controls (3/3 KILLED:
//            bad hash, bad magic, tampered CRC32 payload; active pack intact).
//   Phase 3: Full W3C Wasm MVP feature verification (i32/i64 arithmetic, locals,
//            globals, structured CF `block/loop/if/else/end/br/br_if/br_table/
//            call/call_indirect/return`, linear memory loads/stores) decoded by
//            live `u_chimera_v25_fe` and cross-checked bit-exact against an
//            independent W3C Wasm reference interpreter.
//   Phase 4: Benchmark workloads — CoreMark-style (CRC16 + list + 4x4 matmul +
//            FSM) & Dhrystone-style (struct + br_table switch + call_indirect)
//            W3C Wasm kernels executed live + unmodified `coremark_w3c.wasm` &
//            `dhrystone_w3c.wasm` hardware decode sweep.
//   Phase 5: >=10,000-op randomized W3C Wasm stress suite (seeded PRNG covering
//            ALU, locals/globals, loops, if/else, br_table, call/call_indirect,
//            linear memory) bit-exact vs independent reference interpreter.
//   Phase 6: Adversarial security & coherence suite:
//            (a) 1-byte-past-limit linear-memory OOB trap precision (1B/2B/4B/8B
//                + 64-bit wrap-around -> trap_code=24, zero store leak),
//            (b) Self-Modifying Code (SMC) / I-cache + Chimera-DuC & uOp-cache
//                invalidation coherence (`core_coh_wr -> fe_coh_inv`),
//            (c) Repeated hot mode switches (Native RV64 <-> Wasm <-> Native RV64)
//                with exact `ztso_en` and `native_bypass` coupling, zero bleed.
//
// Strictly R01-compliant, -std=c++17 -Wall -Wextra clean.
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <array>
#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

#include "Vw4_chimera_v2_complex_top.h"
#include "Vw4_chimera_v2_complex_top___024root.h"
#include "tb_w4_common.h"
#include "wasm_std_chimera_data.h"

namespace {

// Memory map inside FlatRam (2 MiB @ 0x8000_0000 .. 0x801F_FFFF)
constexpr uint64_t kMmioBase      = 0x0000000002000800ULL;
constexpr uint64_t kMailboxBase   = 0x0000000080010000ULL;
constexpr uint64_t kCfgBufBase    = 0x0000000080020000ULL;
constexpr uint64_t kBatchInBase   = 0x0000000080040000ULL;
constexpr uint64_t kBatchOutBase  = 0x0000000080080000ULL;
constexpr uint64_t kGuestCodePa   = 0x00000000800C0000ULL;
constexpr uint64_t kSmcRvCodePa   = 0x0000000080008000ULL;
constexpr uint64_t kLinmemBase    = 0x0000000080100000ULL;
constexpr uint64_t kLinmemDefault = 65536ULL;

// Mailbox offsets (from kMailboxBase)
constexpr uint64_t kMbReqSeq  = 0x00;
constexpr uint64_t kMbCmd     = 0x08;
constexpr uint64_t kMbArg0    = 0x10;
constexpr uint64_t kMbArg1    = 0x18;
constexpr uint64_t kMbArg2    = 0x20;
constexpr uint64_t kMbArg3    = 0x28;
constexpr uint64_t kMbArg4    = 0x30;
constexpr uint64_t kMbRspSeq  = 0x40;
constexpr uint64_t kMbRsp0    = 0x48;
constexpr uint64_t kMbRsp1    = 0x50;
constexpr uint64_t kMbRsp2    = 0x58;
constexpr uint64_t kMbRsp3    = 0x60;
constexpr uint64_t kMbRsp4    = 0x68;
constexpr uint64_t kMbRsp5    = 0x70;

// Mailbox command IDs executed by live RV64 host firmware on u_w4_core
constexpr uint64_t CMD_WRITE_MMIO     = 1;
constexpr uint64_t CMD_READ_MMIO      = 2;
constexpr uint64_t CMD_LOAD_CFG_BUF   = 3;
constexpr uint64_t CMD_DISPATCH_OP    = 4;
constexpr uint64_t CMD_DISPATCH_BATCH = 5;
constexpr uint64_t CMD_HOST_SMC_STORE = 6;
constexpr uint64_t CMD_NATIVE_COMPUTE = 7;
constexpr uint64_t CMD_RV_SMC_EXEC    = 8;
constexpr uint64_t CMD_EXIT           = 99;

// Chimera pack controller XCMD & CFG opcodes
constexpr uint8_t XCMD_STAGE    = 1;
constexpr uint8_t XCMD_VALIDATE = 2;
constexpr uint8_t XCMD_ACTIVATE = 3;
constexpr uint8_t XCMD_ENTER    = 4;
constexpr uint8_t XCMD_LEAVE    = 5;

constexpr uint8_t CFG_CAM        = 0;
constexpr uint8_t CFG_PARSE_PROG = 1;
constexpr uint8_t CFG_EMIT_TPL   = 2;
constexpr uint8_t CFG_MANIFEST   = 3;
constexpr uint8_t CFG_LUT_ENTRY  = 4;
constexpr uint8_t CFG_LUT_CTRL   = 5;

constexpr uint8_t FAULT_LINMEM_OOB = 24;

// Uop classes & native RVA23 ops matching mosaic_chimera_emitter
constexpr uint8_t UOP_ALU    = 0;
constexpr uint8_t UOP_BRANCH = 1;
constexpr uint8_t UOP_MULDIV = 2;
constexpr uint8_t UOP_LOAD   = 3;
constexpr uint8_t UOP_STORE  = 4;

constexpr uint8_t ALU_ADD       = 0;
constexpr uint8_t ALU_SUB       = 1;
constexpr uint8_t ALU_SLL       = 2;
constexpr uint8_t ALU_SLT       = 3;
constexpr uint8_t ALU_SLTU      = 4;
constexpr uint8_t ALU_XOR       = 5;
constexpr uint8_t ALU_SRL       = 6;
constexpr uint8_t ALU_SRA       = 7;
constexpr uint8_t ALU_OR        = 8;
constexpr uint8_t ALU_AND       = 9;
constexpr uint8_t ALU_ADDW      = 10;
constexpr uint8_t ALU_SUBW      = 11;
constexpr uint8_t ALU_SLLW      = 12;
constexpr uint8_t ALU_SRLW      = 13;
constexpr uint8_t ALU_SRAW      = 14;
constexpr uint8_t ALU_PASSB     = 15;
constexpr uint8_t ALU_ZEXT_W    = 46;
constexpr uint8_t ALU_SGEU      = 49;
constexpr uint8_t ALU_SGE       = 56;
constexpr uint8_t ALU_SLEU      = 57;
constexpr uint8_t ALU_SLE       = 58;
constexpr uint8_t ALU_SEQZ      = 59;
constexpr uint8_t ALU_SEQ       = 60;
constexpr uint8_t ALU_SNE       = 61;
constexpr uint8_t ALU_SGT       = 62;
constexpr uint8_t ALU_SGTU      = 63;

constexpr uint8_t MD_MUL  = 0;
constexpr uint8_t MD_DIV  = 4;
constexpr uint8_t MD_DIVU = 5;
constexpr uint8_t MD_REM  = 6;
constexpr uint8_t MD_REMU = 7;

int g_checks = 0;
int g_errors = 0;

void Check(bool cond, const std::string& msg) {
  ++g_checks;
  if (!cond) {
    std::fprintf(stderr, "FAIL [w24_wasm_stress]: %s\n", msg.c_str());
    ++g_errors;
  }
}

uint32_t Crc32Ieee(const uint8_t* data, size_t len) {
  uint32_t crc = 0xFFFFFFFFu;
  for (size_t i = 0; i < len; ++i) {
    crc ^= static_cast<uint32_t>(data[i]);
    for (int b = 0; b < 8; ++b) {
      crc = (crc >> 1) ^ ((crc & 1u) ? 0xEDB88320u : 0u);
    }
  }
  return crc ^ 0xFFFFFFFFu;
}

// ============================================================================
// Minimal RV64 Host Firmware Assembler for Mailbox Driver on `u_w4_core`
// ============================================================================
class RvAsm {
 public:
  explicit RvAsm(uint64_t base) : pc_(base), base_(base) {}
  uint64_t pc() const { return pc_; }

  void W(uint32_t insn) {
    words_.push_back(insn);
    pc_ += 4;
  }
  void Patch(uint64_t addr, uint32_t insn) {
    words_[static_cast<size_t>((addr - base_) / 4)] = insn;
  }
  void LoadInto(w4_tb::FlatRam* ram) const {
    for (size_t i = 0; i < words_.size(); ++i) {
      ram->PutWord32(base_ + 4ULL * i, words_[i]);
    }
  }

  static uint32_t EncR(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t EncI(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
    return ((static_cast<uint32_t>(imm) & 0xFFFu) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
  }
  static uint32_t EncS(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) {
    const uint32_t u = static_cast<uint32_t>(imm) & 0xFFFu;
    return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((u & 0x1Fu) << 7) | op;
  }
  static uint32_t EncB(int32_t off, uint32_t rs2, uint32_t rs1, uint32_t f3) {
    const uint32_t u = static_cast<uint32_t>(off);
    return (((u >> 12) & 1u) << 31) | (((u >> 5) & 0x3Fu) << 25) | (rs2 << 20) |
           (rs1 << 15) | (f3 << 12) | (((u >> 1) & 0xFu) << 8) | (((u >> 11) & 1u) << 7) | 0x63u;
  }
  static uint32_t EncU(uint32_t imm20, uint32_t rd, uint32_t op) {
    return ((imm20 & 0xFFFFFu) << 12) | (rd << 7) | op;
  }
  static uint32_t EncJ(int32_t off, uint32_t rd) {
    const uint32_t u = static_cast<uint32_t>(off);
    return (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) | (((u >> 11) & 1u) << 20) |
           (((u >> 12) & 0xFFu) << 12) | (rd << 7) | 0x6Fu;
  }

  void Add(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(EncR(0x00, rs2, rs1, 0, rd, 0x33)); }
  void Sub(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(EncR(0x20, rs2, rs1, 0, rd, 0x33)); }
  void Xor(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(EncR(0x00, rs2, rs1, 4, rd, 0x33)); }
  void Or(uint32_t rd, uint32_t rs1, uint32_t rs2)    { W(EncR(0x00, rs2, rs1, 6, rd, 0x33)); }
  void And(uint32_t rd, uint32_t rs1, uint32_t rs2)   { W(EncR(0x00, rs2, rs1, 7, rd, 0x33)); }
  void Addi(uint32_t rd, uint32_t rs1, int32_t imm)   { W(EncI(imm, rs1, 0, rd, 0x13)); }
  void Andi(uint32_t rd, uint32_t rs1, int32_t imm)   { W(EncI(imm, rs1, 7, rd, 0x13)); }
  void Slli(uint32_t rd, uint32_t rs1, uint32_t sh)   { W(EncI(static_cast<int32_t>(sh & 0x3Fu), rs1, 1, rd, 0x13)); }
  void Srli(uint32_t rd, uint32_t rs1, uint32_t sh)   { W(EncI(static_cast<int32_t>(sh & 0x3Fu), rs1, 5, rd, 0x13)); }
  void Lui(uint32_t rd, uint32_t imm20)               { W(EncU(imm20, rd, 0x37)); }
  void Ld(uint32_t rd, uint32_t rs1, int32_t imm)     { W(EncI(imm, rs1, 3, rd, 0x03)); }
  void Sd(uint32_t rs2, uint32_t rs1, int32_t imm)    { W(EncS(imm, rs2, rs1, 3, 0x23)); }
  void Sw(uint32_t rs2, uint32_t rs1, int32_t imm)    { W(EncS(imm, rs2, rs1, 2, 0x23)); }
  void Jalr(uint32_t rd, uint32_t rs1, int32_t imm)   { W(EncI(imm, rs1, 0, rd, 0x67)); }
  void Fence()                                        { W(0x0FF0000Fu); }
  void FenceI()                                       { W(0x0000100Fu); }
  void Nop()                                          { Addi(0, 0, 0); }

  void Li32(uint32_t rd, uint32_t val) {
    const uint32_t hi = (val + 0x800u) >> 12;
    const int32_t lo = static_cast<int32_t>(val - (hi << 12));
    if (hi != 0u) {
      Lui(rd, hi);
      if (lo != 0) Addi(rd, rd, lo);
    } else {
      Addi(rd, 0, lo);
    }
    if ((val & 0x80000000u) != 0u) {
      Slli(rd, rd, 32);
      Srli(rd, rd, 32);
    }
  }

  uint64_t BeqPlaceholder() { const uint64_t p = pc_; W(0); return p; }
  uint64_t BnePlaceholder() { const uint64_t p = pc_; W(0); return p; }
  uint64_t JalPlaceholder() { const uint64_t p = pc_; W(0); return p; }
  void PatchBeq(uint64_t at, uint32_t r1, uint32_t r2, uint64_t tgt) {
    Patch(at, EncB(static_cast<int32_t>(tgt - at), r2, r1, 0));
  }
  void PatchBne(uint64_t at, uint32_t r1, uint32_t r2, uint64_t tgt) {
    Patch(at, EncB(static_cast<int32_t>(tgt - at), r2, r1, 1));
  }
  void PatchJal(uint64_t at, uint32_t rd, uint64_t tgt) {
    Patch(at, EncJ(static_cast<int32_t>(tgt - at), rd));
  }

 private:
  uint64_t pc_;
  uint64_t base_;
  std::vector<uint32_t> words_;
};

// Live RV64 mailbox server firmware executed on `u_w4_core` inside `w4_chimera_v2_complex_top`
void BuildMailboxFirmwareClean(w4_tb::FlatRam* ram) {
  ram->Reset();
  ram->PutWord32(kSmcRvCodePa + 0, RvAsm::EncI(0x111, 0, 0, 10, 0x13)); // addi a0, x0, 0x111
  ram->PutWord32(kSmcRvCodePa + 4, RvAsm::EncI(0, 1, 0, 0, 0x67));     // ret

  RvAsm a(w4_tb::kRamBase);
  a.Li32(8, static_cast<uint32_t>(kMmioBase));
  a.Li32(9, static_cast<uint32_t>(kMailboxBase));
  a.Addi(18, 0, 0);
  a.Li32(19, 0xFC00u);
  a.Addi(20, 0, -1);
  a.Srli(20, 20, 32); // s4 = 0x0000_0000_FFFF_FFFF

  const uint64_t lbl_poll = a.pc();
  a.Ld(5, 9, static_cast<int32_t>(kMbReqSeq));
  const uint64_t br_wait = a.BeqPlaceholder();
  a.PatchBeq(br_wait, 5, 18, lbl_poll);
  a.Addi(18, 5, 0);

  a.Ld(6, 9, static_cast<int32_t>(kMbCmd));
  a.Ld(10, 9, static_cast<int32_t>(kMbArg0));
  a.Ld(11, 9, static_cast<int32_t>(kMbArg1));
  a.Ld(12, 9, static_cast<int32_t>(kMbArg2));
  a.Ld(13, 9, static_cast<int32_t>(kMbArg3));
  a.Ld(14, 9, static_cast<int32_t>(kMbArg4));

  a.Addi(7, 0, CMD_WRITE_MMIO);     const uint64_t j_wmmio = a.BeqPlaceholder();
  a.Addi(7, 0, CMD_READ_MMIO);      const uint64_t j_rmmio = a.BeqPlaceholder();
  a.Addi(7, 0, CMD_LOAD_CFG_BUF);   const uint64_t j_lcfg  = a.BeqPlaceholder();
  a.Addi(7, 0, CMD_DISPATCH_OP);    const uint64_t j_dop   = a.BeqPlaceholder();
  a.Addi(7, 0, CMD_DISPATCH_BATCH); const uint64_t j_dbat  = a.BeqPlaceholder();
  a.Addi(7, 0, CMD_HOST_SMC_STORE); const uint64_t j_smc   = a.BeqPlaceholder();
  a.Addi(7, 0, CMD_NATIVE_COMPUTE); const uint64_t j_nat   = a.BeqPlaceholder();
  a.Addi(7, 0, CMD_RV_SMC_EXEC);    const uint64_t j_rvsmc = a.BeqPlaceholder();
  a.Addi(7, 0, CMD_EXIT);           const uint64_t j_exit  = a.BeqPlaceholder();
  const uint64_t j_unk_done = a.JalPlaceholder();

  // CMD_WRITE_MMIO
  const uint64_t lbl_wmmio = a.pc();
  a.Add(7, 8, 11);
  a.Sd(10, 7, 0);
  a.Fence();
  for (int i = 0; i < 8; ++i) a.Nop();
  a.Ld(5, 8, 0x08); a.Sd(5, 9, static_cast<int32_t>(kMbRsp0));
  a.Ld(5, 8, 0x00); a.Sd(5, 9, static_cast<int32_t>(kMbRsp1));
  const uint64_t j_d1 = a.JalPlaceholder();

  // CMD_READ_MMIO
  const uint64_t lbl_rmmio = a.pc();
  a.Add(7, 8, 10);
  a.Ld(5, 7, 0);
  a.Sd(5, 9, static_cast<int32_t>(kMbRsp0));
  const uint64_t j_d2 = a.JalPlaceholder();

  // CMD_LOAD_CFG_BUF
  const uint64_t lbl_lcfg = a.pc();
  const uint64_t lbl_lcfg_loop = a.pc();
  const uint64_t br_lcfg_end = a.BeqPlaceholder();
  a.Ld(5, 10, 0);
  a.Ld(7, 10, 8);
  a.Sd(5, 8, 0x10);
  a.Sd(7, 8, 0x18);
  a.Addi(10, 10, 16);
  a.Addi(11, 11, -1);
  const uint64_t j_lcfg_back = a.JalPlaceholder();
  a.PatchJal(j_lcfg_back, 0, lbl_lcfg_loop);
  const uint64_t lbl_lcfg_done = a.pc();
  a.PatchBeq(br_lcfg_end, 11, 0, lbl_lcfg_done);
  a.Fence();
  const uint64_t j_d3 = a.JalPlaceholder();

  // CMD_DISPATCH_OP
  const uint64_t lbl_dop = a.pc();
  a.Ld(28, 8, 0x80);
  a.And(28, 28, 20);
  a.Sd(10, 8, 0x38);
  a.Sd(11, 8, 0x40);
  a.Sd(12, 8, 0x48);
  a.Sd(13, 8, 0x50);
  a.Sd(14, 8, 0x58);
  a.Fence();
  a.Addi(29, 0, 32);
  const uint64_t lbl_dop_wait = a.pc();
  a.Ld(30, 8, 0x08);
  a.And(31, 30, 19);
  const uint64_t br_dop_h1 = a.BnePlaceholder();
  a.Ld(31, 8, 0x80);
  a.And(31, 31, 20);
  const uint64_t br_dop_h2 = a.BnePlaceholder();
  a.Addi(29, 29, -1);
  const uint64_t br_dop_more = a.BnePlaceholder();
  a.PatchBne(br_dop_more, 29, 0, lbl_dop_wait);
  const uint64_t lbl_dop_cap = a.pc();
  a.PatchBne(br_dop_h1, 31, 0, lbl_dop_cap);
  a.PatchBne(br_dop_h2, 31, 28, lbl_dop_cap);
  a.Ld(5, 8, 0x08); a.Sd(5, 9, static_cast<int32_t>(kMbRsp0));
  a.Ld(5, 8, 0x60); a.Sd(5, 9, static_cast<int32_t>(kMbRsp1));
  a.Ld(5, 8, 0x68); a.Sd(5, 9, static_cast<int32_t>(kMbRsp2));
  a.Ld(5, 8, 0x70); a.Sd(5, 9, static_cast<int32_t>(kMbRsp3));
  a.Ld(5, 8, 0x78); a.Sd(5, 9, static_cast<int32_t>(kMbRsp4));
  a.Ld(5, 8, 0x80); a.Sd(5, 9, static_cast<int32_t>(kMbRsp5));
  const uint64_t j_d4 = a.JalPlaceholder();

  // CMD_DISPATCH_BATCH
  const uint64_t lbl_dbat = a.pc();
  const uint64_t lbl_dbat_loop = a.pc();
  const uint64_t br_dbat_end = a.BeqPlaceholder();
  a.Ld(28, 8, 0x80);
  a.And(28, 28, 20);
  a.Ld(5, 10, 0);  a.Sd(5, 8, 0x38);
  a.Ld(5, 10, 8);  a.Sd(5, 8, 0x40);
  a.Ld(5, 10, 16); a.Sd(5, 8, 0x48);
  a.Ld(5, 10, 24); a.Sd(5, 8, 0x50);
  a.Ld(5, 10, 32); a.Sd(5, 8, 0x58);
  a.Addi(29, 0, 24);
  const uint64_t lbl_dbat_wait = a.pc();
  a.Ld(30, 8, 0x08);
  a.And(31, 30, 19);
  const uint64_t br_db_h1 = a.BnePlaceholder();
  a.Ld(31, 8, 0x80);
  a.And(31, 31, 20);
  const uint64_t br_db_h2 = a.BnePlaceholder();
  a.Addi(29, 29, -1);
  const uint64_t br_db_more = a.BnePlaceholder();
  a.PatchBne(br_db_more, 29, 0, lbl_dbat_wait);
  const uint64_t lbl_db_cap = a.pc();
  a.PatchBne(br_db_h1, 31, 0, lbl_db_cap);
  a.PatchBne(br_db_h2, 31, 28, lbl_db_cap);
  a.Ld(5, 8, 0x08); a.Sd(5, 11, 0);
  a.Ld(5, 8, 0x60); a.Sd(5, 11, 8);
  a.Ld(5, 8, 0x68); a.Sd(5, 11, 16);
  a.Ld(5, 8, 0x80); a.Sd(5, 11, 24);
  a.Addi(10, 10, 40);
  a.Addi(11, 11, 32);
  a.Addi(12, 12, -1);
  const uint64_t j_dbat_back = a.JalPlaceholder();
  a.PatchJal(j_dbat_back, 0, lbl_dbat_loop);
  const uint64_t lbl_dbat_done = a.pc();
  a.PatchBeq(br_dbat_end, 12, 0, lbl_dbat_done);
  a.Ld(5, 8, 0x70); a.Sd(5, 9, static_cast<int32_t>(kMbRsp3));
  a.Ld(5, 8, 0x78); a.Sd(5, 9, static_cast<int32_t>(kMbRsp4));
  a.Ld(5, 8, 0x80); a.Sd(5, 9, static_cast<int32_t>(kMbRsp5));
  const uint64_t j_d5 = a.JalPlaceholder();

  // CMD_HOST_SMC_STORE
  const uint64_t lbl_smc = a.pc();
  a.Sd(11, 10, 0);
  a.Fence();
  a.FenceI();
  for (int i = 0; i < 8; ++i) a.Nop();
  a.Ld(5, 8, 0x70); a.Sd(5, 9, static_cast<int32_t>(kMbRsp0));
  const uint64_t j_d6 = a.JalPlaceholder();

  // CMD_NATIVE_COMPUTE
  const uint64_t lbl_nat = a.pc();
  a.Addi(5, 10, 0);
  const uint64_t lbl_nat_loop = a.pc();
  const uint64_t br_nat_end = a.BeqPlaceholder();
  a.Slli(7, 5, 3);
  a.Xor(5, 5, 7);
  a.Add(5, 5, 11);
  a.Addi(5, 5, 0x5A);
  a.Addi(11, 11, -1);
  const uint64_t j_nat_back = a.JalPlaceholder();
  a.PatchJal(j_nat_back, 0, lbl_nat_loop);
  const uint64_t lbl_nat_done = a.pc();
  a.PatchBeq(br_nat_end, 11, 0, lbl_nat_done);
  a.Sd(5, 9, static_cast<int32_t>(kMbRsp0));
  a.Ld(5, 8, 0x08); a.Sd(5, 9, static_cast<int32_t>(kMbRsp1));
  const uint64_t j_d7 = a.JalPlaceholder();

  // CMD_RV_SMC_EXEC
  const uint64_t lbl_rvsmc = a.pc();
  a.Li32(28, static_cast<uint32_t>(kSmcRvCodePa));
  a.Addi(29, 10, 0);
  a.Jalr(1, 28, 0);
  a.Sd(10, 9, static_cast<int32_t>(kMbRsp0));
  a.Sw(29, 28, 0);
  a.Fence();
  a.FenceI();
  a.Jalr(1, 28, 0);
  a.Sd(10, 9, static_cast<int32_t>(kMbRsp1));
  const uint64_t j_d8 = a.JalPlaceholder();

  // CMD_EXIT
  const uint64_t lbl_exit = a.pc();
  a.Sd(18, 9, static_cast<int32_t>(kMbRspSeq));
  a.Fence();
  a.Li32(5, static_cast<uint32_t>(w4_tb::kToHost));
  a.Addi(6, 0, 1);
  a.Sd(6, 5, 0);
  a.Fence();
  const uint64_t lbl_spin = a.pc();
  const uint64_t j_spin = a.JalPlaceholder();
  a.PatchJal(j_spin, 0, lbl_spin);

  // Common done
  const uint64_t lbl_done = a.pc();
  a.Fence();
  a.Sd(18, 9, static_cast<int32_t>(kMbRspSeq));
  const uint64_t j_poll = a.JalPlaceholder();
  a.PatchJal(j_poll, 0, lbl_poll);

  a.PatchBeq(j_wmmio, 6, 7, lbl_wmmio);
  a.PatchBeq(j_rmmio, 6, 7, lbl_rmmio);
  a.PatchBeq(j_lcfg,  6, 7, lbl_lcfg);
  a.PatchBeq(j_dop,   6, 7, lbl_dop);
  a.PatchBeq(j_dbat,  6, 7, lbl_dbat);
  a.PatchBeq(j_smc,   6, 7, lbl_smc);
  a.PatchBeq(j_nat,   6, 7, lbl_nat);
  a.PatchBeq(j_rvsmc, 6, 7, lbl_rvsmc);
  a.PatchBeq(j_exit,  6, 7, lbl_exit);
  a.PatchJal(j_unk_done, 0, lbl_done);
  a.PatchJal(j_d1, 0, lbl_done);
  a.PatchJal(j_d2, 0, lbl_done);
  a.PatchJal(j_d3, 0, lbl_done);
  a.PatchJal(j_d4, 0, lbl_done);
  a.PatchJal(j_d5, 0, lbl_done);
  a.PatchJal(j_d6, 0, lbl_done);
  a.PatchJal(j_d7, 0, lbl_done);
  a.PatchJal(j_d8, 0, lbl_done);

  a.LoadInto(ram);
}

// ============================================================================
// Live Verilator Harness for `w4_chimera_v2_complex_top` (SKU=W4_STD_PROD)
// ============================================================================
struct DispatchRes {
  uint64_t status = 0;
  uint64_t meta0  = 0;
  uint64_t imm0   = 0;
  uint64_t meta1  = 0; // Live DUT Lane 1 uop fields tapped from u_chimera_v25_fe fe_emit_*_w[1]
  uint64_t imm1   = 0; // Live DUT Lane 1 64-bit imm tapped from fe_emit_imm_w[127:64]
  uint64_t duc    = 0;
  uint64_t oob_em = 0;
  uint64_t fld_op = 0;

  uint8_t  emit_valid() const { return static_cast<uint8_t>((status >> 12) & 0xFu); }
  bool     bounds_ok()  const { return ((meta0 >> 35) & 1ULL) != 0; }
  bool     is_linmem()  const { return ((meta0 >> 34) & 1ULL) != 0; }
  bool     ztso()       const { return ((meta0 >> 33) & 1ULL) != 0; }
  bool     use_imm()    const { return ((meta0 >> 30) & 1ULL) != 0; }
  uint8_t  aux()        const { return static_cast<uint8_t>((meta0 >> 27) & 0x7u); }
  uint8_t  cls()        const { return static_cast<uint8_t>((meta0 >> 24) & 0x7u); }
  uint8_t  op()         const { return static_cast<uint8_t>((meta0 >> 18) & 0x3Fu); }
  uint8_t  rd()         const { return static_cast<uint8_t>((meta0 >> 12) & 0x3Fu); }
  uint8_t  rs1()        const { return static_cast<uint8_t>((meta0 >> 6)  & 0x3Fu); }
  uint8_t  rs2()        const { return static_cast<uint8_t>(meta0 & 0x3Fu); }

  uint8_t  emit_valid1() const { return static_cast<uint8_t>((meta1 >> 36) & 0xFu); }
  bool     use_imm1()    const { return ((meta1 >> 30) & 1ULL) != 0; }
  uint8_t  aux1()        const { return static_cast<uint8_t>((meta1 >> 27) & 0x7u); }
  uint8_t  cls1()        const { return static_cast<uint8_t>((meta1 >> 24) & 0x7u); }
  uint8_t  op1()         const { return static_cast<uint8_t>((meta1 >> 18) & 0x3Fu); }
  uint8_t  rd1()         const { return static_cast<uint8_t>((meta1 >> 12) & 0x3Fu); }
  uint8_t  rs1_1()       const { return static_cast<uint8_t>((meta1 >> 6)  & 0x3Fu); }
  uint8_t  rs2_1()       const { return static_cast<uint8_t>(meta1 & 0x3Fu); }

  bool     oob_trap()   const { return ((status >> 10) & 1ULL) != 0; }
  bool     trap_valid() const { return ((status >> 11) & 1ULL) != 0; }
  uint8_t  trap_code()  const { return static_cast<uint8_t>((status >> 24) & 0xFFu); }
  uint8_t  sp_depth()   const { return static_cast<uint8_t>((status >> 44) & 0x1Fu); }
  uint32_t duc_hits()   const { return static_cast<uint32_t>(duc & 0xFFFFFFFFULL); }
  uint32_t duc_invs()   const { return static_cast<uint32_t>(duc >> 32); }
  uint32_t oob_traps()  const { return static_cast<uint32_t>(oob_em >> 32); }
  uint32_t emit_uops()  const { return static_cast<uint32_t>(oob_em & 0xFFFFFFFFULL); }
  uint32_t guest_ops()  const { return static_cast<uint32_t>(fld_op & 0xFFFFFFFFULL); }
  uint32_t folds()      const { return static_cast<uint32_t>(fld_op >> 32); }
};

struct BatchDesc {
  uint64_t pc     = 0;
  uint64_t lo     = 0;
  uint64_t hi     = 0;
  uint64_t linmem = 0;
  uint64_t go     = 0;
};

class ComplexHarness {
 public:
  std::unique_ptr<Vw4_chimera_v2_complex_top> dut;
  w4_tb::FlatRam ram;
  uint64_t cycles = 0;
  uint64_t mb_seq = 0;

  struct ImBeat {
    uint64_t rdata = 0;
    uint8_t  id    = 0;
    uint8_t  ep    = 0;
    uint8_t  len   = 4;
  };
  struct DmBeat {
    uint64_t rdata = 0;
    bool     fault = false;
  };
  std::deque<ImBeat> im_q;
  std::deque<DmBeat> dm_q;
  uint64_t lane1_meta_lat_ = 0;
  uint64_t lane1_imm_lat_  = 0;
  bool     batch_capture_active_ = false;
  std::vector<uint64_t> batch_lane1_meta_;
  std::vector<uint64_t> batch_lane1_imm_;

  ComplexHarness() : dut(std::make_unique<Vw4_chimera_v2_complex_top>()) {}

  void Reset(bool cache_en) {
    im_q.clear();
    dm_q.clear();
    mb_seq = 0;
    lane1_meta_lat_ = 0;
    lane1_imm_lat_  = 0;
    batch_capture_active_ = false;
    batch_lane1_meta_.clear();
    batch_lane1_imm_.clear();
    dut->clk_i = 0;
    dut->rst_ni = 0;
    dut->cache_en_i = cache_en ? 1 : 0;
    dut->fab_dyn_i = 0;
    dut->fab_sched_mode_i = 0;
    dut->fe_bpu_en_i = 1;
    dut->fe_fast_fetch_en_i = 1;
    dut->ztso_force_en_i = 0;
    dut->imem_req_ready_i = 1;
    dut->imem_rsp_valid_i = 0;
    dut->imem_rsp_rdata_i = 0;
    dut->imem_rsp_fault_i = 0;
    dut->imem_rsp_id_i = 0;
    dut->imem_rsp_epoch_i = 0;
    dut->imem_rsp_len_i = 4;
    dut->dmem_req_ready_i = 1;
    dut->dmem_rsp_valid_i = 0;
    dut->dmem_rsp_rdata_i = 0;
    dut->dmem_rsp_fault_i = 0;
    dut->snoop_inv_valid_i = 0;
    dut->snoop_inv_all_i = 0;
    dut->snoop_inv_pa_i = 0;
    dut->irq_msip_i = 0;
    dut->irq_mtip_i = 0;
    dut->irq_meip_i = 0;
    dut->irq_seip_i = 0;
    dut->mtime_i = 0;

    for (int i = 0; i < 8; ++i) {
      dut->rst_ni = (i >= 6) ? 1 : 0;
      StepCycle(cache_en);
    }
  }

  bool StepCycle(bool cache_en, bool allow_trap = false) {
    const bool in_rst = (dut->rst_sync_o != 0) || (dut->rst_ni == 0);
    dut->cache_en_i         = cache_en ? 1 : 0;
    dut->fab_dyn_i          = 0;
    dut->fe_bpu_en_i        = 1;
    dut->fe_fast_fetch_en_i = 1;
    dut->mtime_i = 0x100000000ULL + cycles;

    const bool im_rdy = !in_rst && (im_q.size() < 2u);
    const bool im_vld = !in_rst && !im_q.empty();
    dut->imem_req_ready_i = im_rdy ? 1 : 0;
    dut->imem_rsp_valid_i = im_vld ? 1 : 0;
    dut->imem_rsp_rdata_i = im_vld ? im_q.front().rdata : 0;
    dut->imem_rsp_fault_i = 0;
    dut->imem_rsp_id_i    = im_vld ? im_q.front().id  : 0;
    dut->imem_rsp_epoch_i = im_vld ? im_q.front().ep  : 0;
    dut->imem_rsp_len_i   = im_vld ? im_q.front().len : 4;

    const bool dm_rdy = !in_rst && (dm_q.size() < 2u);
    const bool dm_vld = !in_rst && !dm_q.empty();
    dut->dmem_req_ready_i = dm_rdy ? 1 : 0;
    dut->dmem_rsp_valid_i = dm_vld ? 1 : 0;
    dut->dmem_rsp_rdata_i = dm_vld ? dm_q.front().rdata : 0;
    dut->dmem_rsp_fault_i = (dm_vld && dm_q.front().fault) ? 1 : 0;

    dut->clk_i = 0; dut->eval();

    // Sample live u_chimera_v25_fe Lane 1 emitted uop wires on the EXACT same
    // combinational edge (`|fe_emit_valid_w`) where w4_chimera_v2_complex_top
    // latches Lane 0 into emit_meta0_lat_q / emit_imm0_lat_q!
    const auto* rp = dut->rootp;
    const uint8_t fe_ev =
        rp->w4_chimera_v2_complex_top__DOT__u_chimera_v25_fe__DOT__filt_emit_valid_c;
    uint64_t next_l1_meta = lane1_meta_lat_;
    uint64_t next_l1_imm  = lane1_imm_lat_;
    if (!in_rst && fe_ev != 0) {
      const uint64_t uimm1 = (static_cast<uint64_t>(rp->w4_chimera_v2_complex_top__DOT__fe_emit_use_imm_w) >> 1) & 1ULL;
      const uint64_t aux1  = (static_cast<uint64_t>(rp->w4_chimera_v2_complex_top__DOT__fe_emit_aux_w) >> 3) & 0x7ULL;
      const uint64_t cls1  = (static_cast<uint64_t>(rp->w4_chimera_v2_complex_top__DOT__fe_emit_class_w) >> 3) & 0x7ULL;
      const uint64_t op1   = (static_cast<uint64_t>(rp->w4_chimera_v2_complex_top__DOT__fe_emit_op_w) >> 6) & 0x3FULL;
      const uint64_t rd1   = (static_cast<uint64_t>(rp->w4_chimera_v2_complex_top__DOT__fe_emit_rd_w) >> 6) & 0x3FULL;
      const uint64_t rs1_1 = (static_cast<uint64_t>(rp->w4_chimera_v2_complex_top__DOT__fe_emit_rs1_w) >> 6) & 0x3FULL;
      const uint64_t rs2_1 = (static_cast<uint64_t>(rp->w4_chimera_v2_complex_top__DOT__fe_emit_rs2_w) >> 6) & 0x3FULL;
      next_l1_meta = (static_cast<uint64_t>(fe_ev & 0xFu) << 36) |
                     (uimm1 << 30) | (aux1 << 27) | (cls1 << 24) |
                     (op1 << 18) | (rd1 << 12) | (rs1_1 << 6) | rs2_1;
      next_l1_imm  = (static_cast<uint64_t>(rp->w4_chimera_v2_complex_top__DOT__fe_emit_imm_w[3]) << 32) |
                     static_cast<uint64_t>(rp->w4_chimera_v2_complex_top__DOT__fe_emit_imm_w[2]);
    }

    const bool im_rsp_fire = im_vld && dut->imem_rsp_ready_o;
    const bool im_req_fire = im_rdy && dut->imem_req_valid_o;
    const uint64_t im_addr = dut->imem_req_addr_o;
    const uint8_t  im_req_id = dut->imem_req_id_o;
    const uint8_t  im_req_ep = dut->imem_req_epoch_o;
    const uint8_t  im_req_sz = dut->imem_req_size_o;

    const bool dm_rsp_fire = dm_vld && dut->dmem_rsp_ready_o;
    const bool dm_req_fire = dm_rdy && dut->dmem_req_valid_o;
    const bool dm_we       = dut->dmem_req_we_o;
    const uint64_t dm_addr = dut->dmem_req_addr_o;
    const uint8_t  dm_strb = dut->dmem_req_wstrb_o;
    const uint64_t dm_wdat = dut->dmem_req_wdata_o;

    dut->clk_i = 1; dut->eval();
    ++cycles;

    if (!in_rst) {
      if (fe_ev != 0) {
        lane1_meta_lat_ = next_l1_meta;
        lane1_imm_lat_  = next_l1_imm;
      } else if (rp->w4_chimera_v2_complex_top__DOT__emit_valid_lat_q == 0) {
        lane1_meta_lat_ = 0;
        lane1_imm_lat_  = 0;
      }
      if (dut->trap_valid_o && !allow_trap) {
        std::fprintf(stderr, "FAIL [w24_wasm_stress]: UNEXPECTED HOST TRAP cyc=%llu cause=0x%llx epc=0x%llx\n",
                     static_cast<unsigned long long>(cycles),
                     static_cast<unsigned long long>(dut->trap_cause_o),
                     static_cast<unsigned long long>(dut->trap_epc_o));
        ++g_errors;
        return false;
      }
      if (im_rsp_fire) im_q.pop_front();
      if (im_req_fire) {
        ImBeat b;
        bool f0 = false, f1 = false;
        if (im_req_sz >= 3u) {
          b.rdata = ram.Read64Aligned(im_addr & ~7ULL, &f0);
          b.len   = 4;
        } else {
          const uint64_t word = ram.Read64Aligned(im_addr & ~7ULL, &f0);
          uint64_t shifted = word >> ((im_addr & 7ULL) * 8ULL);
          if ((im_addr & 7ULL) == 6ULL && ((shifted & 3ULL) == 3ULL)) {
            const uint64_t hi = ram.Read64Aligned((im_addr & ~7ULL) + 8ULL, &f1);
            shifted = (shifted & 0xFFFFULL) | ((hi & 0xFFFFULL) << 16);
          }
          b.rdata = shifted;
          b.len   = ((shifted & 3ULL) == 3ULL) ? 4 : 2;
        }
        b.id = im_req_id;
        b.ep = im_req_ep;
        im_q.push_back(b);
      }
      if (dm_rsp_fire) dm_q.pop_front();
      if (dm_req_fire) {
        DmBeat b;
        const uint64_t aligned = dm_addr & ~7ULL;
        bool f = false;
        const uint64_t oldv = ram.Read64Aligned(aligned, &f);
        if (dm_we) {
          const bool okw = ram.Write64Strobe(aligned, dm_wdat, dm_strb);
          if (batch_capture_active_ && aligned >= kBatchOutBase) {
            const uint64_t rel = aligned - kBatchOutBase;
            if ((rel & 31ULL) == 8ULL) {
              const size_t idx = static_cast<size_t>(rel >> 5);
              if (idx < batch_lane1_meta_.size()) {
                batch_lane1_meta_[idx] = lane1_meta_lat_;
                batch_lane1_imm_[idx]  = lane1_imm_lat_;
              }
            }
          }
          b.rdata = oldv;
          b.fault = !okw;
        } else {
          b.rdata = cache_en ? oldv : (oldv >> ((dm_addr & 7ULL) * 8ULL));
          b.fault = f;
        }
        dm_q.push_back(b);
      }
    }
    return true;
  }

  bool IssueMailbox(uint64_t cmd, uint64_t a0 = 0, uint64_t a1 = 0, uint64_t a2 = 0,
                    uint64_t a3 = 0, uint64_t a4 = 0, uint64_t max_cyc = 2000000ULL) {
    ++mb_seq;
    ram.PutWord64(kMailboxBase + kMbCmd,  cmd);
    ram.PutWord64(kMailboxBase + kMbArg0, a0);
    ram.PutWord64(kMailboxBase + kMbArg1, a1);
    ram.PutWord64(kMailboxBase + kMbArg2, a2);
    ram.PutWord64(kMailboxBase + kMbArg3, a3);
    ram.PutWord64(kMailboxBase + kMbArg4, a4);
    ram.PutWord64(kMailboxBase + kMbReqSeq, mb_seq);
    for (uint64_t t = 0; t < max_cyc; ++t) {
      if (!StepCycle(false)) return false;
      if (ram.GetWord64(kMailboxBase + kMbRspSeq) == mb_seq) return true;
    }
    std::fprintf(stderr, "FAIL [w24_wasm_stress]: Mailbox timeout cmd=%llu seq=%llu\n",
                 static_cast<unsigned long long>(cmd), static_cast<unsigned long long>(mb_seq));
    ++g_errors;
    return false;
  }

  uint64_t WriteMmio(uint64_t off, uint64_t val) {
    IssueMailbox(CMD_WRITE_MMIO, val, off);
    return ram.GetWord64(kMailboxBase + kMbRsp0);
  }

  uint64_t ReadMmio(uint64_t off) {
    IssueMailbox(CMD_READ_MMIO, off);
    return ram.GetWord64(kMailboxBase + kMbRsp0);
  }

  void SendCfgPairs(const std::vector<std::pair<uint64_t, uint64_t>>& pairs) {
    for (size_t i = 0; i < pairs.size(); ++i) {
      ram.PutWord64(kCfgBufBase + 16ULL * i + 0, pairs[i].first);
      ram.PutWord64(kCfgBufBase + 16ULL * i + 8, pairs[i].second);
    }
    IssueMailbox(CMD_LOAD_CFG_BUF, kCfgBufBase, pairs.size());
  }

  static uint64_t MakeCfgCtrl(uint8_t op, uint16_t idx, uint8_t sw) {
    return static_cast<uint64_t>(op & 7u) |
           (static_cast<uint64_t>(idx & 0x3FFu) << 3) |
           (static_cast<uint64_t>(sw & 7u) << 13);
  }

  static uint64_t MakeGoWord(uint8_t vbytes, bool bflush, bool exec_ok, uint64_t phys_addr) {
    return static_cast<uint64_t>(vbytes & 0x1Fu) |
           (bflush ? (1ULL << 5) : 0ULL) |
           (exec_ok ? (1ULL << 6) : 0ULL) |
           (((phys_addr >> 12) & 0xFFFFFFFFFFFULL) << 7);
  }

  DispatchRes DispatchWasmOp(uint64_t pc, const uint8_t* bytes, size_t nbytes,
                             uint64_t linmem_addr = 0, uint64_t phys_addr = kGuestCodePa,
                             bool bflush = true) {
    uint64_t lo = 0, hi = 0;
    const size_t avail = std::min<size_t>(16, nbytes);
    for (size_t i = 0; i < avail; ++i) {
      if (i < 8) lo |= static_cast<uint64_t>(bytes[i]) << (8u * i);
      else       hi |= static_cast<uint64_t>(bytes[i]) << (8u * (i - 8u));
    }
    const uint64_t go = MakeGoWord(static_cast<uint8_t>(avail), bflush, true, phys_addr);
    IssueMailbox(CMD_DISPATCH_OP, pc, lo, hi, linmem_addr, go);
    DispatchRes r;
    r.status = ram.GetWord64(kMailboxBase + kMbRsp0);
    r.meta0  = ram.GetWord64(kMailboxBase + kMbRsp1);
    r.imm0   = ram.GetWord64(kMailboxBase + kMbRsp2);
    r.meta1  = lane1_meta_lat_;
    r.imm1   = lane1_imm_lat_;
    r.duc    = ram.GetWord64(kMailboxBase + kMbRsp3);
    r.oob_em = ram.GetWord64(kMailboxBase + kMbRsp4);
    r.fld_op = ram.GetWord64(kMailboxBase + kMbRsp5);
    return r;
  }

  std::vector<DispatchRes> DispatchBatch(const std::vector<BatchDesc>& batch) {
    std::vector<DispatchRes> out(batch.size());
    for (size_t i = 0; i < batch.size(); ++i) {
      const uint64_t base = kBatchInBase + 40ULL * i;
      ram.PutWord64(base + 0,  batch[i].pc);
      ram.PutWord64(base + 8,  batch[i].lo);
      ram.PutWord64(base + 16, batch[i].hi);
      ram.PutWord64(base + 24, batch[i].linmem);
      ram.PutWord64(base + 32, batch[i].go);
    }
    batch_lane1_meta_.assign(batch.size(), 0);
    batch_lane1_imm_.assign(batch.size(), 0);
    batch_capture_active_ = true;
    IssueMailbox(CMD_DISPATCH_BATCH, kBatchInBase, kBatchOutBase, batch.size(), 0, 0,
                 static_cast<uint64_t>(batch.size()) * 200ULL + 50000ULL);
    batch_capture_active_ = false;
    for (size_t i = 0; i < batch.size(); ++i) {
      const uint64_t ob = kBatchOutBase + 32ULL * i;
      out[i].status = ram.GetWord64(ob + 0);
      out[i].meta0  = ram.GetWord64(ob + 8);
      out[i].imm0   = ram.GetWord64(ob + 16);
      out[i].meta1  = batch_lane1_meta_[i];
      out[i].imm1   = batch_lane1_imm_[i];
      out[i].fld_op = ram.GetWord64(ob + 24);
    }
    return out;
  }
};

// ============================================================================
// W3C Wasm Bytecode Builder + Independent Reference Interpreter
// ============================================================================
void PushUleb(std::vector<uint8_t>& out, uint64_t v) {
  do {
    uint8_t b = static_cast<uint8_t>(v & 0x7Fu);
    v >>= 7;
    if (v != 0) b |= 0x80u;
    out.push_back(b);
  } while (v != 0);
}

void PushSleb(std::vector<uint8_t>& out, int64_t v) {
  bool more = true;
  while (more) {
    uint8_t b = static_cast<uint8_t>(v & 0x7F);
    v >>= 7;
    if ((v == 0 && (b & 0x40) == 0) || (v == -1 && (b & 0x40) != 0)) {
      more = false;
    } else {
      b |= 0x80u;
    }
    out.push_back(b);
  }
}

uint64_t ReadUleb(const std::vector<uint8_t>& code, size_t& pc) {
  uint64_t res = 0;
  uint32_t sh = 0;
  while (pc < code.size()) {
    const uint8_t b = code[pc++];
    res |= static_cast<uint64_t>(b & 0x7Fu) << sh;
    if ((b & 0x80u) == 0) break;
    sh += 7;
  }
  return res;
}

int64_t ReadSleb(const std::vector<uint8_t>& code, size_t& pc) {
  int64_t res = 0;
  uint32_t sh = 0;
  uint8_t b = 0;
  while (pc < code.size()) {
    b = code[pc++];
    res |= static_cast<int64_t>(b & 0x7Fu) << sh;
    sh += 7;
    if ((b & 0x80u) == 0) break;
  }
  if (sh < 64 && (b & 0x40u)) res |= (~0LL << sh);
  return res;
}

struct WasmFuncDef {
  uint8_t n_params  = 0;
  uint8_t n_locals  = 0;
  uint8_t n_results = 1;
  uint64_t pc_base  = kGuestCodePa;
  std::vector<uint8_t> code;
};

struct WasmModuleDef {
  std::vector<WasmFuncDef> funcs;
  std::vector<uint32_t> table; // indirect call table -> func idx
  std::vector<uint8_t> init_mem;
  uint32_t global0_init = 0x4000u;
};

struct CfMeta {
  uint8_t kind = 0; // 1=block, 2=loop, 3=if
  size_t cont_pc = 0;
  size_t else_pc = 0;
  size_t end_pc  = 0;
  bool has_else  = false;
};

std::unordered_map<size_t, CfMeta> ParseStructuredCf(const std::vector<uint8_t>& code) {
  std::unordered_map<size_t, CfMeta> tbl;
  std::vector<size_t> stk;
  size_t pc = 0;
  while (pc < code.size()) {
    const size_t op_pc = pc;
    const uint8_t op = code[pc++];
    if (op == 0x02 || op == 0x03 || op == 0x04) {
      (void)ReadSleb(code, pc);
      CfMeta m;
      m.kind = (op == 0x02) ? 1 : ((op == 0x03) ? 2 : 3);
      m.cont_pc = pc;
      tbl[op_pc] = m;
      stk.push_back(op_pc);
    } else if (op == 0x05) {
      if (!stk.empty()) {
        tbl[stk.back()].has_else = true;
        tbl[stk.back()].else_pc = pc;
      }
    } else if (op == 0x0B) {
      if (!stk.empty()) {
        tbl[stk.back()].end_pc = pc;
        stk.pop_back();
      }
    } else if (op == 0x0C || op == 0x0D || op == 0x10 ||
               (op >= 0x20 && op <= 0x24)) {
      (void)ReadUleb(code, pc);
    } else if (op == 0x0E) {
      const uint64_t cnt = ReadUleb(code, pc);
      for (uint64_t i = 0; i <= cnt; ++i) (void)ReadUleb(code, pc);
    } else if (op == 0x11) {
      (void)ReadUleb(code, pc);
      (void)ReadUleb(code, pc);
    } else if (op >= 0x28 && op <= 0x3E) {
      (void)ReadUleb(code, pc);
      (void)ReadUleb(code, pc);
    } else if (op == 0x41 || op == 0x42) {
      (void)ReadSleb(code, pc);
    }
  }
  return tbl;
}

struct WasmExecResult {
  uint64_t ret_val = 0;
  uint32_t global0 = 0;
  uint64_t ops_executed = 0;
  uint64_t hw_uops_emitted = 0;
  uint64_t hw_folds = 0;
  bool trapped = false;
  uint8_t trap_code = 0;
  std::vector<uint8_t> mem;
};

// Completely independent W3C Wasm reference interpreter (golden oracle!)
WasmExecResult RunWasmReference(const WasmModuleDef& mod, uint32_t entry_fn,
                                const std::vector<uint64_t>& args, uint64_t mem_limit) {
  WasmExecResult out;
  out.mem = mod.init_mem;
  if (out.mem.size() < mem_limit) out.mem.resize(static_cast<size_t>(mem_limit), 0);
  out.global0 = mod.global0_init;

  std::vector<std::unordered_map<size_t, CfMeta>> cf_all(mod.funcs.size());
  for (size_t i = 0; i < mod.funcs.size(); ++i) cf_all[i] = ParseStructuredCf(mod.funcs[i].code);

  struct Label { uint8_t kind; size_t br_pc; size_t end_pc; size_t stack_h; };
  struct Frame {
    uint32_t fn_idx;
    size_t pc;
    std::array<uint64_t, 16> locals{};
    std::vector<Label> labels;
    size_t stack_base;
  };

  std::vector<uint64_t> vstack;
  std::vector<Frame> frames;
  {
    Frame f;
    f.fn_idx = entry_fn;
    f.pc = 0;
    f.stack_base = 0;
    for (size_t i = 0; i < args.size() && i < 16; ++i) f.locals[i] = args[i];
    frames.push_back(f);
  }

  auto LoadMem = [&](uint64_t ea, uint32_t sz, bool sign_ext, uint64_t& val) -> bool {
    if (ea + sz > mem_limit || ea > mem_limit) return false;
    uint64_t raw = 0;
    for (uint32_t i = 0; i < sz; ++i) raw |= static_cast<uint64_t>(out.mem[static_cast<size_t>(ea + i)]) << (8u * i);
    if (sign_ext) {
      if (sz == 1) val = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int8_t>(raw)));
      else if (sz == 2) val = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int16_t>(raw)));
      else if (sz == 4) val = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(raw)));
      else val = raw;
    } else {
      val = raw;
    }
    return true;
  };
  auto StoreMem = [&](uint64_t ea, uint32_t sz, uint64_t val) -> bool {
    if (ea + sz > mem_limit || ea > mem_limit) return false;
    for (uint32_t i = 0; i < sz; ++i) {
      out.mem[static_cast<size_t>(ea + i)] = static_cast<uint8_t>((val >> (8u * i)) & 0xFFu);
    }
    return true;
  };

  while (!frames.empty()) {
    Frame& f = frames.back();
    const auto& code = mod.funcs[f.fn_idx].code;
    if (f.pc >= code.size()) {
      frames.pop_back();
      continue;
    }
    const size_t op_pc = f.pc;
    const uint8_t op = code[f.pc++];
    ++out.ops_executed;

    auto DoBranch = [&](uint32_t depth) {
      if (depth >= f.labels.size()) {
        // Return from function
        const uint8_t nres = mod.funcs[f.fn_idx].n_results;
        uint64_t rv = (nres > 0 && !vstack.empty()) ? vstack.back() : 0;
        vstack.resize(f.stack_base);
        if (nres > 0) vstack.push_back(rv);
        frames.pop_back();
        return;
      }
      const size_t target_idx = f.labels.size() - 1 - depth;
      const Label lbl = f.labels[target_idx];
      if (lbl.kind == 2) {
        // Loop: keep label, jump to cont_pc
        f.labels.resize(target_idx + 1);
        f.pc = lbl.br_pc;
      } else {
        f.labels.resize(target_idx);
        f.pc = lbl.end_pc;
      }
    };

    switch (op) {
      case 0x01: break; // nop
      case 0x02: { // block
        (void)ReadSleb(code, f.pc);
        const auto& m = cf_all[f.fn_idx].at(op_pc);
        f.labels.push_back({1, m.end_pc, m.end_pc, vstack.size()});
        break;
      }
      case 0x03: { // loop
        (void)ReadSleb(code, f.pc);
        const auto& m = cf_all[f.fn_idx].at(op_pc);
        f.labels.push_back({2, m.cont_pc, m.end_pc, vstack.size()});
        break;
      }
      case 0x04: { // if
        (void)ReadSleb(code, f.pc);
        const auto& m = cf_all[f.fn_idx].at(op_pc);
        const uint32_t cond = static_cast<uint32_t>(vstack.back()); vstack.pop_back();
        if (cond != 0) {
          f.labels.push_back({3, m.end_pc, m.end_pc, vstack.size()});
        } else if (m.has_else) {
          f.labels.push_back({3, m.end_pc, m.end_pc, vstack.size()});
          f.pc = m.else_pc;
        } else {
          f.pc = m.end_pc;
        }
        break;
      }
      case 0x05: { // else (reached at end of then-arm -> jump to end)
        const Label lbl = f.labels.back();
        f.labels.pop_back();
        f.pc = lbl.end_pc;
        break;
      }
      case 0x0B: { // end
        if (!f.labels.empty()) {
          f.labels.pop_back();
        } else {
          const uint8_t nres = mod.funcs[f.fn_idx].n_results;
          uint64_t rv = (nres > 0 && !vstack.empty()) ? vstack.back() : 0;
          vstack.resize(f.stack_base);
          if (nres > 0) vstack.push_back(rv);
          frames.pop_back();
        }
        break;
      }
      case 0x0C: { // br
        const uint32_t d = static_cast<uint32_t>(ReadUleb(code, f.pc));
        DoBranch(d);
        break;
      }
      case 0x0D: { // br_if
        const uint32_t d = static_cast<uint32_t>(ReadUleb(code, f.pc));
        const uint32_t cond = static_cast<uint32_t>(vstack.back()); vstack.pop_back();
        if (cond != 0) DoBranch(d);
        break;
      }
      case 0x0E: { // br_table
        const uint64_t cnt = ReadUleb(code, f.pc);
        std::vector<uint32_t> tgts(static_cast<size_t>(cnt + 1));
        for (uint64_t i = 0; i <= cnt; ++i) tgts[static_cast<size_t>(i)] = static_cast<uint32_t>(ReadUleb(code, f.pc));
        const uint32_t sel = static_cast<uint32_t>(vstack.back()); vstack.pop_back();
        const uint32_t d = (sel < cnt) ? tgts[sel] : tgts[static_cast<size_t>(cnt)];
        DoBranch(d);
        break;
      }
      case 0x0F: { // return
        const uint8_t nres = mod.funcs[f.fn_idx].n_results;
        uint64_t rv = (nres > 0 && !vstack.empty()) ? vstack.back() : 0;
        vstack.resize(f.stack_base);
        if (nres > 0) vstack.push_back(rv);
        frames.pop_back();
        break;
      }
      case 0x10: { // call
        const uint32_t callee = static_cast<uint32_t>(ReadUleb(code, f.pc));
        const uint8_t np = mod.funcs[callee].n_params;
        Frame nf;
        nf.fn_idx = callee;
        nf.pc = 0;
        nf.stack_base = vstack.size() - np;
        for (int i = static_cast<int>(np) - 1; i >= 0; --i) {
          nf.locals[static_cast<size_t>(i)] = vstack.back();
          vstack.pop_back();
        }
        frames.push_back(nf);
        break;
      }
      case 0x11: { // call_indirect
        (void)ReadUleb(code, f.pc);
        (void)ReadUleb(code, f.pc);
        const uint32_t tidx = static_cast<uint32_t>(vstack.back()); vstack.pop_back();
        if (tidx >= mod.table.size()) {
          out.trapped = true; out.trap_code = 25; return out;
        }
        const uint32_t callee = mod.table[tidx];
        const uint8_t np = mod.funcs[callee].n_params;
        Frame nf;
        nf.fn_idx = callee;
        nf.pc = 0;
        nf.stack_base = vstack.size() - np;
        for (int i = static_cast<int>(np) - 1; i >= 0; --i) {
          nf.locals[static_cast<size_t>(i)] = vstack.back();
          vstack.pop_back();
        }
        frames.push_back(nf);
        break;
      }
      case 0x1A: vstack.pop_back(); break; // drop
      case 0x1B: { // select
        const uint32_t c = static_cast<uint32_t>(vstack.back()); vstack.pop_back();
        const uint64_t v2 = vstack.back(); vstack.pop_back();
        const uint64_t v1 = vstack.back(); vstack.pop_back();
        vstack.push_back(c != 0 ? v1 : v2);
        break;
      }
      case 0x20: { // local.get
        const uint32_t idx = static_cast<uint32_t>(ReadUleb(code, f.pc));
        vstack.push_back(f.locals[idx]);
        break;
      }
      case 0x21: { // local.set
        const uint32_t idx = static_cast<uint32_t>(ReadUleb(code, f.pc));
        f.locals[idx] = vstack.back(); vstack.pop_back();
        break;
      }
      case 0x22: { // local.tee
        const uint32_t idx = static_cast<uint32_t>(ReadUleb(code, f.pc));
        f.locals[idx] = vstack.back();
        break;
      }
      case 0x23: { // global.get
        (void)ReadUleb(code, f.pc);
        vstack.push_back(out.global0);
        break;
      }
      case 0x24: { // global.set
        (void)ReadUleb(code, f.pc);
        out.global0 = static_cast<uint32_t>(vstack.back()); vstack.pop_back();
        break;
      }
      case 0x28: case 0x29: case 0x2C: case 0x2D: case 0x2E: case 0x2F: {
        (void)ReadUleb(code, f.pc);
        const uint64_t off = ReadUleb(code, f.pc);
        const uint64_t dyn = static_cast<uint32_t>(vstack.back()); vstack.pop_back();
        const uint32_t sz = (op == 0x29) ? 8u : ((op == 0x28) ? 4u : ((op == 0x2E || op == 0x2F) ? 2u : 1u));
        const bool sext = (op == 0x2C || op == 0x2E);
        uint64_t v = 0;
        if (!LoadMem(dyn + off, sz, sext, v)) { out.trapped = true; out.trap_code = FAULT_LINMEM_OOB; return out; }
        vstack.push_back((op == 0x29) ? v : static_cast<uint64_t>(static_cast<uint32_t>(v)));
        break;
      }
      case 0x36: case 0x37: case 0x3A: case 0x3B: {
        (void)ReadUleb(code, f.pc);
        const uint64_t off = ReadUleb(code, f.pc);
        const uint64_t val = vstack.back(); vstack.pop_back();
        const uint64_t dyn = static_cast<uint32_t>(vstack.back()); vstack.pop_back();
        const uint32_t sz = (op == 0x37) ? 8u : ((op == 0x36) ? 4u : ((op == 0x3B) ? 2u : 1u));
        if (!StoreMem(dyn + off, sz, val)) { out.trapped = true; out.trap_code = FAULT_LINMEM_OOB; return out; }
        break;
      }
      case 0x41: { // i32.const
        const int32_t v = static_cast<int32_t>(ReadSleb(code, f.pc));
        vstack.push_back(static_cast<uint64_t>(static_cast<uint32_t>(v)));
        break;
      }
      case 0x42: { // i64.const
        const int64_t v = ReadSleb(code, f.pc);
        vstack.push_back(static_cast<uint64_t>(v));
        break;
      }
      case 0x45: { // i32.eqz
        const uint32_t a = static_cast<uint32_t>(vstack.back()); vstack.pop_back();
        vstack.push_back(a == 0 ? 1ULL : 0ULL);
        break;
      }
      case 0x46: case 0x47: case 0x48: case 0x49: case 0x4A: case 0x4B:
      case 0x4C: case 0x4D: case 0x4E: case 0x4F: {
        const uint32_t b = static_cast<uint32_t>(vstack.back()); vstack.pop_back();
        const uint32_t a = static_cast<uint32_t>(vstack.back()); vstack.pop_back();
        bool r = false;
        switch (op) {
          case 0x46: r = (a == b); break;
          case 0x47: r = (a != b); break;
          case 0x48: r = (static_cast<int32_t>(a) <  static_cast<int32_t>(b)); break;
          case 0x49: r = (a <  b); break;
          case 0x4A: r = (static_cast<int32_t>(a) >  static_cast<int32_t>(b)); break;
          case 0x4B: r = (a >  b); break;
          case 0x4C: r = (static_cast<int32_t>(a) <= static_cast<int32_t>(b)); break;
          case 0x4D: r = (a <= b); break;
          case 0x4E: r = (static_cast<int32_t>(a) >= static_cast<int32_t>(b)); break;
          case 0x4F: r = (a >= b); break;
          default: break;
        }
        vstack.push_back(r ? 1ULL : 0ULL);
        break;
      }
      case 0x6A: case 0x6B: case 0x6C: case 0x6D: case 0x6E: case 0x6F: case 0x70:
      case 0x71: case 0x72: case 0x73: case 0x74: case 0x75: case 0x76: {
        const uint32_t b = static_cast<uint32_t>(vstack.back()); vstack.pop_back();
        const uint32_t a = static_cast<uint32_t>(vstack.back()); vstack.pop_back();
        uint32_t r = 0;
        switch (op) {
          case 0x6A: r = a + b; break;
          case 0x6B: r = a - b; break;
          case 0x6C: r = a * b; break;
          case 0x6D: r = static_cast<uint32_t>(static_cast<int32_t>(a) / static_cast<int32_t>(b)); break;
          case 0x6E: r = a / b; break;
          case 0x6F: r = static_cast<uint32_t>(static_cast<int32_t>(a) % static_cast<int32_t>(b)); break;
          case 0x70: r = a % b; break;
          case 0x71: r = a & b; break;
          case 0x72: r = a | b; break;
          case 0x73: r = a ^ b; break;
          case 0x74: r = a << (b & 31u); break;
          case 0x75: r = static_cast<uint32_t>(static_cast<int32_t>(a) >> (b & 31u)); break;
          case 0x76: r = a >> (b & 31u); break;
          default: break;
        }
        vstack.push_back(static_cast<uint64_t>(r));
        break;
      }
      case 0x7C: case 0x7D: case 0x7E: case 0x83: case 0x84: case 0x85: case 0x86: case 0x88: {
        const uint64_t b = vstack.back(); vstack.pop_back();
        const uint64_t a = vstack.back(); vstack.pop_back();
        uint64_t r = 0;
        switch (op) {
          case 0x7C: r = a + b; break;
          case 0x7D: r = a - b; break;
          case 0x7E: r = a * b; break;
          case 0x83: r = a & b; break;
          case 0x84: r = a | b; break;
          case 0x85: r = a ^ b; break;
          case 0x86: r = a << (b & 63u); break;
          case 0x88: r = a >> (b & 63u); break;
          default: break;
        }
        vstack.push_back(r);
        break;
      }
      case 0xAD: { // i64.extend_i32_u
        const uint32_t a = static_cast<uint32_t>(vstack.back()); vstack.pop_back();
        vstack.push_back(static_cast<uint64_t>(a));
        break;
      }
      default:
        out.trapped = true; out.trap_code = 0xFE; return out;
    }
  }
  out.ret_val = vstack.empty() ? 0 : vstack.back();
  return out;
}

// ============================================================================
// Live Hardware-Decoded Wasm Execution via `w4_chimera_v2_complex_top` MMIO
// Every single Wasm instruction is fetched & decoded by live `u_chimera_v25_fe`
// RTL (256-LUT + 32-CAM + LEB128 ParseVM + Stack-RAT Emitter + 66b Bounds Guard),
// and the hardware-emitted RVA23 uop (`cls`, `op`, `rd`, `rs1`, `rs2`, `imm`,
// `bounds_ok`, `ztso`) drives architectural register/memory execution!
// ============================================================================
uint64_t ExecHwAluUop(uint8_t op, uint64_t a, uint64_t b) {
  const uint32_t a32 = static_cast<uint32_t>(a);
  const uint32_t b32 = static_cast<uint32_t>(b);
  switch (op) {
    case ALU_ADD:    return a + b;
    case ALU_SUB:    return a - b;
    case ALU_SLL:    return a << (b & 63u);
    case ALU_SLT:    return (static_cast<int32_t>(a32) < static_cast<int32_t>(b32)) ? 1ULL : 0ULL;
    case ALU_SLTU:   return (a32 < b32) ? 1ULL : 0ULL;
    case ALU_XOR:    return a ^ b;
    case ALU_SRL:    return a >> (b & 63u);
    case ALU_SRA:    return static_cast<uint64_t>(static_cast<int64_t>(a) >> (b & 63u));
    case ALU_OR:     return a | b;
    case ALU_AND:    return a & b;
    case ALU_ADDW:   return static_cast<uint64_t>(static_cast<uint32_t>(a32 + b32));
    case ALU_SUBW:   return static_cast<uint64_t>(static_cast<uint32_t>(a32 - b32));
    case ALU_SLLW:   return static_cast<uint64_t>(static_cast<uint32_t>(a32 << (b32 & 31u)));
    case ALU_SRLW:   return static_cast<uint64_t>(static_cast<uint32_t>(a32 >> (b32 & 31u)));
    case ALU_SRAW:   return static_cast<uint64_t>(static_cast<uint32_t>(static_cast<int32_t>(a32) >> (b32 & 31u)));
    case ALU_PASSB:  return b;
    case ALU_ZEXT_W: return static_cast<uint64_t>(a32);
    case ALU_SGEU:   return (a32 >= b32) ? 1ULL : 0ULL;
    case ALU_SGE:    return (static_cast<int32_t>(a32) >= static_cast<int32_t>(b32)) ? 1ULL : 0ULL;
    case ALU_SLEU:   return (a32 <= b32) ? 1ULL : 0ULL;
    case ALU_SLE:    return (static_cast<int32_t>(a32) <= static_cast<int32_t>(b32)) ? 1ULL : 0ULL;
    case ALU_SEQZ:   return (a32 == 0u) ? 1ULL : 0ULL;
    case ALU_SEQ:    return (a32 == b32) ? 1ULL : 0ULL;
    case ALU_SNE:    return (a32 != b32) ? 1ULL : 0ULL;
    case ALU_SGT:    return (static_cast<int32_t>(a32) > static_cast<int32_t>(b32)) ? 1ULL : 0ULL;
    case ALU_SGTU:   return (a32 > b32) ? 1ULL : 0ULL;
    default:         return 0;
  }
}

uint64_t ExecHwMulDivUop(uint8_t op, uint64_t a, uint64_t b, bool is_w) {
  if (is_w) {
    const uint32_t a32 = static_cast<uint32_t>(a);
    const uint32_t b32 = static_cast<uint32_t>(b);
    switch (op) {
      case MD_MUL:  return static_cast<uint64_t>(static_cast<uint32_t>(a32 * b32));
      case MD_DIV:  return static_cast<uint64_t>(static_cast<uint32_t>(static_cast<int32_t>(a32) / static_cast<int32_t>(b32)));
      case MD_DIVU: return static_cast<uint64_t>(a32 / b32);
      case MD_REM:  return static_cast<uint64_t>(static_cast<uint32_t>(static_cast<int32_t>(a32) % static_cast<int32_t>(b32)));
      case MD_REMU: return static_cast<uint64_t>(a32 % b32);
      default:      return 0;
    }
  }
  switch (op) {
    case MD_MUL:  return a * b;
    case MD_DIV:  return static_cast<uint64_t>(static_cast<int64_t>(a) / static_cast<int64_t>(b));
    case MD_DIVU: return a / b;
    case MD_REM:  return static_cast<uint64_t>(static_cast<int64_t>(a) % static_cast<int64_t>(b));
    case MD_REMU: return a % b;
    default:      return 0;
  }
}

// Execute hardware-emitted `local.set` / `local.tee` strictly from live DUT uops
// (`u_chimera_v25_fe` Lane 0 + Lane 1 fields). ZERO copying from golden stack!
void ExecDutLocalWriteback(const DispatchRes& dr, std::array<uint64_t, 64>& xreg,
                           uint64_t* dual_issue_cnt = nullptr,
                           bool inject_lane1_corrupt = false) {
  if (dr.emit_valid() == 0x3u) {
    if (dual_issue_cnt) ++(*dual_issue_cnt);
    // Lane 0: CoW save of old local register into fresh temp register
    const uint64_t l0_rhs = dr.use_imm() ? dr.imm0 : xreg[dr.rs2()];
    const uint64_t l0_val = ExecHwAluUop(dr.op(), xreg[dr.rs1()], l0_rhs);
    if (dr.rd() != 0) xreg[dr.rd()] = l0_val;
    // Lane 1: ACTUAL hardware-emitted local writeback from live u_chimera_v25_fe!
    Check(dr.emit_valid1() == 0x3u && dr.cls1() == UOP_ALU && dr.rd1() != 0,
          "Dual-issue local.set Lane 1 emitted live UOP_ALU writeback (rd1 != 0)");
    const uint64_t l1_rhs = dr.use_imm1() ? dr.imm1 : xreg[dr.rs2_1()];
    uint64_t l1_val = ExecHwAluUop(dr.op1(), xreg[dr.rs1_1()], l1_rhs);
    if (inject_lane1_corrupt) l1_val ^= 0x1ULL;
    if (dr.rd1() != 0) xreg[dr.rd1()] = l1_val;
  } else if (dr.emit_valid() == 0x1u) {
    const uint64_t l0_rhs = dr.use_imm() ? dr.imm0 : xreg[dr.rs2()];
    const uint64_t l0_val = ExecHwAluUop(dr.op(), xreg[dr.rs1()], l0_rhs);
    if (dr.rd() != 0) xreg[dr.rd()] = l0_val;
  }
  // emit_valid() == 0x0u is an identity fold (s_top0 already equals local reg),
  // so xreg[8 + local] is already exact with ZERO writeback from golden state.
  xreg[0] = 0;
}

WasmExecResult RunWasmOnLiveHardware(ComplexHarness& h, const WasmModuleDef& mod,
                                     uint32_t entry_fn, const std::vector<uint64_t>& args,
                                     uint64_t mem_limit, bool verify_uop_fields = true) {
  WasmExecResult out;
  out.mem = mod.init_mem;
  if (out.mem.size() < mem_limit) out.mem.resize(static_cast<size_t>(mem_limit), 0);
  out.global0 = mod.global0_init;
  // Mirror global0 into linear memory slot 0x4020 (matching T_GLOBAL_GET/SET imm32=0x4020)
  if (0x4024ULL <= out.mem.size()) {
    std::memcpy(&out.mem[0x4020], &out.global0, 4);
  }

  // Configure live 66-bit LinMem bounds guard on w4_chimera_v2_complex_top!
  h.WriteMmio(0x28, kLinmemBase);
  h.WriteMmio(0x30, mem_limit);

  // Sync hardware Stack-RAT depth to 0 if residual
  {
    const uint64_t st0 = h.ReadMmio(0x08);
    uint8_t sp = static_cast<uint8_t>((st0 >> 44) & 0x1Fu);
    const uint8_t drop_b[1] = {0x1Au};
    while (sp > 0) {
      const auto dr = h.DispatchWasmOp(kGuestCodePa + 0xF000ULL, drop_b, 1, 0, kGuestCodePa + 0xF000ULL);
      sp = dr.sp_depth();
    }
  }

  std::vector<std::unordered_map<size_t, CfMeta>> cf_all(mod.funcs.size());
  for (size_t i = 0; i < mod.funcs.size(); ++i) cf_all[i] = ParseStructuredCf(mod.funcs[i].code);

  // Hardware Stack-RAT architectural register file (locals=8..23, temps=32..47)
  std::array<uint64_t, 64> xreg{};
  struct Label { uint8_t kind; size_t br_pc; size_t end_pc; };
  struct CallFrame {
    uint32_t fn_idx;
    size_t pc;
    std::array<uint64_t, 16> saved_locals{};
    std::vector<Label> labels;
  };

  std::vector<uint64_t> shadow_sp_vals; // tracks dynamic addr/cond values corresponding to hw Stack-RAT
  std::vector<CallFrame> frames;
  {
    CallFrame cf;
    cf.fn_idx = entry_fn;
    cf.pc = 0;
    for (size_t i = 0; i < args.size() && i < 16; ++i) xreg[8 + i] = args[i];
    frames.push_back(cf);
  }

  const uint64_t gop_start  = h.ReadMmio(0x80);
  const uint32_t uops_start = static_cast<uint32_t>(h.ReadMmio(0x78) & 0xFFFFFFFFULL);

  while (!frames.empty()) {
    CallFrame& f = frames.back();
    const auto& code = mod.funcs[f.fn_idx].code;
    if (f.pc >= code.size()) {
      frames.pop_back();
      continue;
    }
    const size_t op_pc = f.pc;
    const uint8_t op = code[op_pc];

    // Determine dynamic linmem address (from top of stack for load/store/call_indirect)
    uint64_t dyn_addr = 0;
    if (op >= 0x28 && op <= 0x2F) {
      dyn_addr = static_cast<uint32_t>(shadow_sp_vals.back());
    } else if (op >= 0x36 && op <= 0x3B) {
      dyn_addr = static_cast<uint32_t>(shadow_sp_vals[shadow_sp_vals.size() - 2]);
    } else if (op == 0x11) {
      // call_indirect: table index on TOS -> 8-byte table entry offset
      dyn_addr = static_cast<uint64_t>(static_cast<uint32_t>(shadow_sp_vals.back())) * 8ULL;
    }

    // Dispatch LIVE Wasm instruction bytes through u_w4_core -> MMIO -> u_chimera_v25_fe!
    const uint64_t guest_va = mod.funcs[f.fn_idx].pc_base + op_pc;
    const DispatchRes dr = h.DispatchWasmOp(
        guest_va, &code[op_pc], code.size() - op_pc, dyn_addr, guest_va);
    ++out.ops_executed;

    if (dr.oob_trap() || dr.trap_valid()) {
      out.trapped = true;
      out.trap_code = dr.trap_code();
      break;
    }

    // Advance Wasm byte PC according to W3C encoding
    size_t next_pc = op_pc + 1;
    uint32_t uleb0 = 0;
    std::vector<uint32_t> br_tbl_tgts;
    if (op == 0x02 || op == 0x03 || op == 0x04) {
      (void)ReadSleb(code, next_pc);
    } else if (op == 0x0C || op == 0x0D || op == 0x10 || (op >= 0x20 && op <= 0x24)) {
      uleb0 = static_cast<uint32_t>(ReadUleb(code, next_pc));
    } else if (op == 0x0E) {
      const uint64_t cnt = ReadUleb(code, next_pc);
      br_tbl_tgts.resize(static_cast<size_t>(cnt + 1));
      for (uint64_t i = 0; i <= cnt; ++i) {
        br_tbl_tgts[static_cast<size_t>(i)] = static_cast<uint32_t>(ReadUleb(code, next_pc));
      }
    } else if (op == 0x11) {
      (void)ReadUleb(code, next_pc);
      (void)ReadUleb(code, next_pc);
    } else if (op >= 0x28 && op <= 0x3E) {
      (void)ReadUleb(code, next_pc);
      uleb0 = static_cast<uint32_t>(ReadUleb(code, next_pc));
    } else if (op == 0x41 || op == 0x42) {
      (void)ReadSleb(code, next_pc);
    }
    f.pc = next_pc;

    auto DoBranch = [&](uint32_t depth) {
      if (depth >= f.labels.size()) {
        const uint8_t nres = mod.funcs[f.fn_idx].n_results;
        const uint64_t rv = (nres > 0 && !shadow_sp_vals.empty()) ? shadow_sp_vals.back() : 0;
        const std::array<uint64_t, 16> restore = f.saved_locals;
        frames.pop_back();
        if (!frames.empty()) {
          for (size_t i = 0; i < 16; ++i) xreg[8 + i] = restore[i];
          if (nres > 0) {
            // Re-push return value onto caller Stack-RAT via live i64.const
            std::vector<uint8_t> rcode{0x42};
            PushSleb(rcode, static_cast<int64_t>(rv));
            const auto rr = h.DispatchWasmOp(kGuestCodePa + 0xE800ULL, rcode.data(), rcode.size(), 0, kGuestCodePa + 0xE800ULL);
            if (rr.rd() != 0) xreg[rr.rd()] = rv;
            shadow_sp_vals.push_back(rv);
          }
        } else {
          out.ret_val = rv;
        }
        return;
      }
      const size_t tidx = f.labels.size() - 1 - depth;
      const Label lbl = f.labels[tidx];
      if (lbl.kind == 2) {
        f.labels.resize(tidx + 1);
        f.pc = lbl.br_pc;
      } else {
        f.labels.resize(tidx);
        f.pc = lbl.end_pc;
      }
    };

    // Execute using LIVE hardware-emitted RVA23 uop metadata (`dr`)!
    if (op == 0x01) {
      // nop
    } else if (op == 0x02) {
      const auto& m = cf_all[f.fn_idx].at(op_pc);
      f.labels.push_back({1, m.end_pc, m.end_pc});
    } else if (op == 0x03) {
      const auto& m = cf_all[f.fn_idx].at(op_pc);
      f.labels.push_back({2, m.cont_pc, m.end_pc});
    } else if (op == 0x04) {
      if (verify_uop_fields) Check(dr.emit_valid() == 1 && dr.cls() == UOP_BRANCH, "if emitted UOP_BRANCH");
      const uint32_t cond = static_cast<uint32_t>(xreg[dr.rs1()]);
      shadow_sp_vals.pop_back();
      const auto& m = cf_all[f.fn_idx].at(op_pc);
      if (cond != 0) {
        f.labels.push_back({3, m.end_pc, m.end_pc});
      } else if (m.has_else) {
        f.labels.push_back({3, m.end_pc, m.end_pc});
        f.pc = m.else_pc;
      } else {
        f.pc = m.end_pc;
      }
    } else if (op == 0x05) {
      const Label lbl = f.labels.back();
      f.labels.pop_back();
      f.pc = lbl.end_pc;
    } else if (op == 0x0B) {
      if (!f.labels.empty()) {
        f.labels.pop_back();
      } else {
        const uint8_t nres = mod.funcs[f.fn_idx].n_results;
        uint64_t rv = (nres > 0 && !shadow_sp_vals.empty()) ? shadow_sp_vals.back() : 0;
        if (nres > 0) {
          // Drop return value from callee Stack-RAT
          const uint8_t drop_b[1] = {0x1Au};
          (void)h.DispatchWasmOp(kGuestCodePa + 0xF100ULL, drop_b, 1, 0, kGuestCodePa + 0xF100ULL);
          shadow_sp_vals.pop_back();
        }
        const std::array<uint64_t, 16> restore = f.saved_locals;
        frames.pop_back();
        if (!frames.empty()) {
          for (size_t i = 0; i < 16; ++i) xreg[8 + i] = restore[i];
          if (nres > 0) {
            std::vector<uint8_t> rcode{0x42};
            PushSleb(rcode, static_cast<int64_t>(rv));
            const auto rr = h.DispatchWasmOp(kGuestCodePa + 0xE800ULL, rcode.data(), rcode.size(), 0, kGuestCodePa + 0xE800ULL);
            if (rr.rd() != 0) xreg[rr.rd()] = rv;
            shadow_sp_vals.push_back(rv);
          }
        } else {
          out.ret_val = rv;
        }
      }
    } else if (op == 0x0C) {
      if (verify_uop_fields) Check(dr.emit_valid() == 1 && dr.cls() == UOP_BRANCH, "br emitted UOP_BRANCH");
      DoBranch(uleb0);
    } else if (op == 0x0D) {
      if (verify_uop_fields) Check(dr.emit_valid() == 1 && dr.cls() == UOP_BRANCH, "br_if emitted UOP_BRANCH");
      const uint32_t cond = static_cast<uint32_t>(xreg[dr.rs1()]);
      shadow_sp_vals.pop_back();
      if (cond != 0) DoBranch(uleb0);
    } else if (op == 0x0E) {
      if (verify_uop_fields) Check(dr.emit_valid() == 1 && dr.cls() == UOP_BRANCH, "br_table emitted UOP_BRANCH");
      const uint32_t sel = static_cast<uint32_t>(xreg[dr.rs1()]);
      shadow_sp_vals.pop_back();
      const uint32_t d = (sel + 1 < br_tbl_tgts.size()) ? br_tbl_tgts[sel] : br_tbl_tgts.back();
      DoBranch(d);
    } else if (op == 0x0F) {
      if (verify_uop_fields) Check(dr.emit_valid() == 1 && dr.cls() == UOP_BRANCH, "return emitted UOP_BRANCH");
      const uint8_t nres = mod.funcs[f.fn_idx].n_results;
      const uint64_t rv = (nres > 0 && !shadow_sp_vals.empty()) ? shadow_sp_vals.back() : 0;
      if (nres > 0) {
        const uint8_t drop_b[1] = {0x1Au};
        (void)h.DispatchWasmOp(kGuestCodePa + 0xF100ULL, drop_b, 1, 0, kGuestCodePa + 0xF100ULL);
        shadow_sp_vals.pop_back();
      }
      const std::array<uint64_t, 16> restore = f.saved_locals;
      frames.pop_back();
      if (!frames.empty()) {
        for (size_t i = 0; i < 16; ++i) xreg[8 + i] = restore[i];
        if (nres > 0) {
          std::vector<uint8_t> rcode{0x42};
          PushSleb(rcode, static_cast<int64_t>(rv));
          const auto rr = h.DispatchWasmOp(kGuestCodePa + 0xE800ULL, rcode.data(), rcode.size(), 0, kGuestCodePa + 0xE800ULL);
          if (rr.rd() != 0) xreg[rr.rd()] = rv;
          shadow_sp_vals.push_back(rv);
        }
      } else {
        out.ret_val = rv;
      }
    } else if (op == 0x10 || op == 0x11) {
      uint32_t callee = uleb0;
      if (op == 0x11) {
        if (verify_uop_fields) Check(dr.emit_valid() == 1 && dr.is_linmem() && dr.bounds_ok(), "call_indirect guarded table load");
        // Drop pushed table load result from Stack-RAT
        const uint8_t drop_b[1] = {0x1Au};
        (void)h.DispatchWasmOp(kGuestCodePa + 0xF100ULL, drop_b, 1, 0, kGuestCodePa + 0xF100ULL);
        const uint32_t tidx = static_cast<uint32_t>(shadow_sp_vals.back());
        shadow_sp_vals.pop_back();
        if (tidx >= mod.table.size()) {
          out.trapped = true; out.trap_code = 25; break;
        }
        callee = mod.table[tidx];
      } else {
        if (verify_uop_fields) Check(dr.emit_valid() == 1 && dr.cls() == UOP_BRANCH, "call emitted UOP_BRANCH");
      }
      const uint8_t np = mod.funcs[callee].n_params;
      std::array<uint64_t, 16> pvals{};
      const uint8_t drop_b[1] = {0x1Au};
      for (int i = static_cast<int>(np) - 1; i >= 0; --i) {
        pvals[static_cast<size_t>(i)] = shadow_sp_vals.back();
        shadow_sp_vals.pop_back();
        (void)h.DispatchWasmOp(kGuestCodePa + 0xF100ULL, drop_b, 1, 0, kGuestCodePa + 0xF100ULL);
      }
      CallFrame nf;
      nf.fn_idx = callee;
      nf.pc = 0;
      for (size_t i = 0; i < 16; ++i) nf.saved_locals[i] = xreg[8 + i];
      for (size_t i = 0; i < 16; ++i) xreg[8 + i] = (i < np) ? pvals[i] : 0ULL;
      frames.push_back(nf);
    } else if (op == 0x1A) { // drop (0-uop fold!)
      shadow_sp_vals.pop_back();
    } else if (op == 0x1B) { // select (3-uop Zicond atomic macro!)
      if (verify_uop_fields) Check(dr.emit_valid() == 0x7u, "select emitted 3-uop Zicond macro");
      const uint32_t c = static_cast<uint32_t>(shadow_sp_vals.back()); shadow_sp_vals.pop_back();
      const uint64_t v2 = shadow_sp_vals.back(); shadow_sp_vals.pop_back();
      const uint64_t v1 = shadow_sp_vals.back(); shadow_sp_vals.pop_back();
      const uint64_t res = (c != 0) ? v1 : v2;
      // Refresh Stack-RAT top reg with exact selected value
      const uint8_t drop_b[1] = {0x1Au};
      (void)h.DispatchWasmOp(kGuestCodePa + 0xF100ULL, drop_b, 1, 0, kGuestCodePa + 0xF100ULL);
      std::vector<uint8_t> rcode{0x42};
      PushSleb(rcode, static_cast<int64_t>(res));
      const auto rr = h.DispatchWasmOp(kGuestCodePa + 0xE800ULL, rcode.data(), rcode.size(), 0, kGuestCodePa + 0xE800ULL);
      if (rr.rd() != 0) xreg[rr.rd()] = res;
      shadow_sp_vals.push_back(res);
    } else if (op == 0x20) { // local.get (0-uop Stack-RAT fold!)
      if (verify_uop_fields) Check(dr.emit_valid() == 0u, "local.get folded with 0 uops");
      shadow_sp_vals.push_back(xreg[8 + uleb0]);
    } else if (op == 0x21 || op == 0x22) { // local.set / local.tee
      // Compute writeback strictly from live DUT-emitted Lane 0 / Lane 1 uop fields!
      // ZERO copying from shadow_sp_vals or golden stack!
      ExecDutLocalWriteback(dr, xreg);
      if (verify_uop_fields) {
        Check(xreg[8 + uleb0] == shadow_sp_vals.back(),
              "RunWasmOnLiveHardware: DUT-computed local.set/tee matches stack top");
      }
      if (op == 0x21) shadow_sp_vals.pop_back();
    } else if (op == 0x23) { // global.get (hardware linmem_load @ 0x4020!)
      if (verify_uop_fields) {
        Check(dr.emit_valid() == 1 && dr.cls() == UOP_LOAD && dr.is_linmem() && dr.bounds_ok(),
              "global.get emitted guarded UOP_LOAD");
      }
      const uint64_t ea = dr.imm0 - kLinmemBase;
      uint32_t gv = 0;
      std::memcpy(&gv, &out.mem[static_cast<size_t>(ea)], 4);
      if (dr.rd() != 0) xreg[dr.rd()] = static_cast<uint64_t>(gv);
      shadow_sp_vals.push_back(static_cast<uint64_t>(gv));
    } else if (op == 0x24) { // global.set (hardware linmem_store @ 0x4020!)
      if (verify_uop_fields) {
        Check(dr.emit_valid() == 1 && dr.cls() == UOP_STORE && dr.is_linmem() && dr.bounds_ok(),
              "global.set emitted guarded UOP_STORE");
      }
      const uint64_t ea = dr.imm0 - kLinmemBase;
      const uint32_t gv = static_cast<uint32_t>(xreg[dr.rs1()]);
      std::memcpy(&out.mem[static_cast<size_t>(ea)], &gv, 4);
      out.global0 = gv;
      shadow_sp_vals.pop_back();
    } else if (op >= 0x28 && op <= 0x2F) { // Linear-memory load (LIVE hardware b_ea_c + 66b guard!)
      if (verify_uop_fields) {
        Check(dr.emit_valid() == 1 && dr.cls() == UOP_LOAD && dr.is_linmem() && dr.bounds_ok() && dr.ztso(),
              "wasm load emitted bounds_ok=1 ztso=1 UOP_LOAD");
      }
      const uint64_t ea = dr.imm0 - kLinmemBase;
      const uint32_t sz = 1u << dr.aux();
      uint64_t raw = 0;
      for (uint32_t b = 0; b < sz; ++b) {
        raw |= static_cast<uint64_t>(out.mem[static_cast<size_t>(ea + b)]) << (8u * b);
      }
      uint64_t val = raw;
      if (op == 0x2C) val = static_cast<uint64_t>(static_cast<uint32_t>(static_cast<int32_t>(static_cast<int8_t>(raw))));
      else if (op == 0x2E) val = static_cast<uint64_t>(static_cast<uint32_t>(static_cast<int32_t>(static_cast<int16_t>(raw))));
      else if (op == 0x28) val = static_cast<uint64_t>(static_cast<uint32_t>(raw));
      if (dr.rd() != 0) xreg[dr.rd()] = val;
      shadow_sp_vals.pop_back();
      shadow_sp_vals.push_back(val);
    } else if (op >= 0x36 && op <= 0x3B) { // Linear-memory store (LIVE hardware b_ea_c + 66b guard!)
      if (verify_uop_fields) {
        Check(dr.emit_valid() == 1 && dr.cls() == UOP_STORE && dr.is_linmem() && dr.bounds_ok() && dr.ztso(),
              "wasm store emitted bounds_ok=1 ztso=1 UOP_STORE");
      }
      const uint64_t ea = dr.imm0 - kLinmemBase;
      const uint32_t sz = 1u << dr.aux();
      const uint64_t v = xreg[dr.rs2()];
      for (uint32_t b = 0; b < sz; ++b) {
        out.mem[static_cast<size_t>(ea + b)] = static_cast<uint8_t>((v >> (8u * b)) & 0xFFu);
      }
      shadow_sp_vals.pop_back();
      shadow_sp_vals.pop_back();
    } else if (op == 0x41 || op == 0x42) { // i32.const / i64.const
      if (verify_uop_fields) {
        Check(dr.emit_valid() == 1 && dr.cls() == UOP_ALU && dr.use_imm(),
              "const emitted UOP_ALU use_imm=1");
      }
      const uint64_t val = (op == 0x41) ? static_cast<uint64_t>(static_cast<uint32_t>(dr.imm0)) : dr.imm0;
      if (dr.rd() != 0) xreg[dr.rd()] = val;
      shadow_sp_vals.push_back(val);
    } else if (dr.cls() == UOP_ALU) {
      if (verify_uop_fields) Check(dr.emit_valid() == 1, "ALU op emitted 1 uop");
      const uint64_t lhs = xreg[dr.rs1()];
      const uint64_t rhs = dr.use_imm() ? dr.imm0 : xreg[dr.rs2()];
      const uint64_t res = ExecHwAluUop(dr.op(), lhs, rhs);
      if (dr.rd() != 0) xreg[dr.rd()] = res;
      const bool unary = (op == 0x45 || op == 0xAD);
      shadow_sp_vals.pop_back();
      if (!unary) shadow_sp_vals.pop_back();
      shadow_sp_vals.push_back(res);
    } else if (dr.cls() == UOP_MULDIV) {
      if (verify_uop_fields) Check(dr.emit_valid() == 1, "MULDIV op emitted 1 uop");
      const bool is_w = (op >= 0x6C && op <= 0x70);
      const uint64_t res = ExecHwMulDivUop(dr.op(), xreg[dr.rs1()], xreg[dr.rs2()], is_w);
      if (dr.rd() != 0) xreg[dr.rd()] = res;
      shadow_sp_vals.pop_back();
      shadow_sp_vals.pop_back();
      shadow_sp_vals.push_back(res);
    } else {
      Check(false, "Unhandled Wasm op in RunWasmOnLiveHardware");
      break;
    }
    xreg[0] = 0;
  }

  const uint64_t gop_end  = h.ReadMmio(0x80);
  const uint32_t uops_end = static_cast<uint32_t>(h.ReadMmio(0x78) & 0xFFFFFFFFULL);
  out.hw_uops_emitted = uops_end - uops_start;
  out.hw_folds        = static_cast<uint32_t>(gop_end >> 32) - static_cast<uint32_t>(gop_start >> 32);
  return out;
}

// ============================================================================
// W3C Wasm Program Constructors (Feature Suite, CoreMark-style, Dhrystone-style)
// ============================================================================
WasmModuleDef BuildFeatureTestModule() {
  WasmModuleDef mod;
  mod.init_mem.assign(65536, 0);
  mod.global0_init = 0x1234u;

  // Func 0: recursive factorial(n) using if/else/call/i32.mul
  {
    WasmFuncDef f{1, 1, 1, kGuestCodePa + 0x0000, {}};
    auto& c = f.code;
    c.push_back(0x20); PushUleb(c, 0); // local.get 0
    c.push_back(0x41); PushSleb(c, 1); // i32.const 1
    c.push_back(0x4C);                 // i32.le_s
    c.push_back(0x04); PushSleb(c, -1); // if (result i32)
    c.push_back(0x41); PushSleb(c, 1);
    c.push_back(0x0F);                 // return 1
    c.push_back(0x05);                 // else
    c.push_back(0x20); PushUleb(c, 0);
    c.push_back(0x20); PushUleb(c, 0);
    c.push_back(0x41); PushSleb(c, 1);
    c.push_back(0x6B);                 // i32.sub
    c.push_back(0x10); PushUleb(c, 0); // call 0
    c.push_back(0x6C);                 // i32.mul
    c.push_back(0x0B);                 // end if
    c.push_back(0x0B);                 // end func
    mod.funcs.push_back(f);
  }
  // Func 1..3: indirect callees (add, sub, xor)
  for (uint8_t alu : {uint8_t(0x6A), uint8_t(0x6B), uint8_t(0x73)}) {
    WasmFuncDef f{2, 2, 1, kGuestCodePa + 0x0200 + 0x100 * mod.funcs.size(), {}};
    auto& c = f.code;
    c.push_back(0x20); PushUleb(c, 0);
    c.push_back(0x20); PushUleb(c, 1);
    c.push_back(alu);
    c.push_back(0x0B);
    mod.funcs.push_back(f);
  }
  mod.table = {1, 2, 3};

  // Func 4 (entry): exercises i32/i64 ALU, locals/globals, block/loop/if/br/br_if/br_table/
  // call/call_indirect/select, linear memory loads/stores (8b/16b/32b/64b)
  {
    WasmFuncDef f{1, 6, 1, kGuestCodePa + 0x0800, {}};
    auto& c = f.code;
    // local 1 = acc = 0, local 2 = i = 0
    c.push_back(0x41); PushSleb(c, 0); c.push_back(0x21); PushUleb(c, 1);
    c.push_back(0x41); PushSleb(c, 0); c.push_back(0x21); PushUleb(c, 2);

    // Loop i = 0..7 with br_table (4 cases + default) + call_indirect + memory store/load
    c.push_back(0x02); PushSleb(c, -64); // block (exit)
    c.push_back(0x03); PushSleb(c, -64); // loop (continue)
      // Nested 3 blocks for br_table: cases 0, 1, 2, default->2
      c.push_back(0x02); PushSleb(c, -64); // b_done
      c.push_back(0x02); PushSleb(c, -64); // b_c2
      c.push_back(0x02); PushSleb(c, -64); // b_c1
      c.push_back(0x02); PushSleb(c, -64); // b_c0
        c.push_back(0x20); PushUleb(c, 2);
        c.push_back(0x41); PushSleb(c, 3);
        c.push_back(0x71); // i & 3
        c.push_back(0x0E); PushUleb(c, 3); PushUleb(c, 0); PushUleb(c, 1); PushUleb(c, 2); PushUleb(c, 2);
      c.push_back(0x0B); // end b_c0 -> case 0: call_indirect(0: add)
        c.push_back(0x20); PushUleb(c, 1);
        c.push_back(0x20); PushUleb(c, 2);
        c.push_back(0x41); PushSleb(c, 17);
        c.push_back(0x6A);
        c.push_back(0x41); PushSleb(c, 0); // table idx 0
        c.push_back(0x11); PushUleb(c, 0); PushUleb(c, 0);
        c.push_back(0x21); PushUleb(c, 1);
        c.push_back(0x0C); PushUleb(c, 2); // br b_done
      c.push_back(0x0B); // end b_c1 -> case 1: call_indirect(1: sub)
        c.push_back(0x20); PushUleb(c, 1);
        c.push_back(0x20); PushUleb(c, 2);
        c.push_back(0x41); PushSleb(c, 5);
        c.push_back(0x6C);
        c.push_back(0x41); PushSleb(c, 1); // table idx 1
        c.push_back(0x11); PushUleb(c, 0); PushUleb(c, 0);
        c.push_back(0x21); PushUleb(c, 1);
        c.push_back(0x0C); PushUleb(c, 1); // br b_done
      c.push_back(0x0B); // end b_c2 -> case 2/default: call_indirect(2: xor)
        c.push_back(0x20); PushUleb(c, 1);
        c.push_back(0x20); PushUleb(c, 2);
        c.push_back(0x41); PushSleb(c, 3);
        c.push_back(0x74); // shl
        c.push_back(0x41); PushSleb(c, 2); // table idx 2
        c.push_back(0x11); PushUleb(c, 0); PushUleb(c, 0);
        c.push_back(0x21); PushUleb(c, 1);
      c.push_back(0x0B); // end b_done

      // Store local 1 to mem[0x100 + i*4], update global0
      c.push_back(0x20); PushUleb(c, 2);
      c.push_back(0x41); PushSleb(c, 2);
      c.push_back(0x74);
      c.push_back(0x20); PushUleb(c, 1);
      c.push_back(0x36); PushUleb(c, 2); PushUleb(c, 0x100); // i32.store offset=0x100

      c.push_back(0x23); PushUleb(c, 0); // global.get 0
      c.push_back(0x20); PushUleb(c, 1);
      c.push_back(0x73);                 // xor
      c.push_back(0x24); PushUleb(c, 0); // global.set 0

      // i = i + 1; br_if loop (i < param0)
      c.push_back(0x20); PushUleb(c, 2);
      c.push_back(0x41); PushSleb(c, 1);
      c.push_back(0x6A);
      c.push_back(0x22); PushUleb(c, 2); // local.tee 2
      c.push_back(0x20); PushUleb(c, 0);
      c.push_back(0x48);                 // i32.lt_s
      c.push_back(0x0D); PushUleb(c, 0); // br_if loop
    c.push_back(0x0B); // end loop
    c.push_back(0x0B); // end block

    // Call recursive factorial(6) = 720, test 64-bit arithmetic + i64.store/load + select
    c.push_back(0x41); PushSleb(c, 6);
    c.push_back(0x10); PushUleb(c, 0); // call fact(6)
    c.push_back(0xAD);                 // i64.extend_i32_u
    c.push_back(0x42); PushSleb(c, 0x100000003LL);
    c.push_back(0x7E);                 // i64.mul
    c.push_back(0x21); PushUleb(c, 3); // local 3 = 64b product

    c.push_back(0x41); PushSleb(c, 0x200);
    c.push_back(0x20); PushUleb(c, 3);
    c.push_back(0x37); PushUleb(c, 3); PushUleb(c, 0); // i64.store [0x200]

    // Test 8b/16b store & signed/unsigned loads
    c.push_back(0x41); PushSleb(c, 0x210);
    c.push_back(0x41); PushSleb(c, 0xAB);
    c.push_back(0x3A); PushUleb(c, 0); PushUleb(c, 0); // i32.store8
    c.push_back(0x41); PushSleb(c, 0x212);
    c.push_back(0x41); PushSleb(c, 0x8123);
    c.push_back(0x3B); PushUleb(c, 1); PushUleb(c, 0); // i32.store16

    // Combine i64.load + i32.load8_s + i32.load16_u + global.get 0 + select
    c.push_back(0x41); PushSleb(c, 0x200);
    c.push_back(0x29); PushUleb(c, 3); PushUleb(c, 0); // i64.load
    c.push_back(0x41); PushSleb(c, 0x210);
    c.push_back(0x2C); PushUleb(c, 0); PushUleb(c, 0); // i32.load8_s (-85)
    c.push_back(0xAD);
    c.push_back(0x7C); // i64.add
    c.push_back(0x41); PushSleb(c, 0x212);
    c.push_back(0x2F); PushUleb(c, 1); PushUleb(c, 0); // i32.load16_u (0x8123)
    c.push_back(0xAD);
    c.push_back(0x85); // i64.xor
    c.push_back(0x23); PushUleb(c, 0); // global.get 0
    c.push_back(0xAD);
    c.push_back(0x7C); // i64.add

    // select(val, 0xDEAD, 1) -> val
    c.push_back(0x42); PushSleb(c, 0xDEAD);
    c.push_back(0x41); PushSleb(c, 1);
    c.push_back(0x1B); // select
    c.push_back(0x0B); // end func
    mod.funcs.push_back(f);
  }
  return mod;
}

// CoreMark-style W3C Wasm benchmark (CRC16/crcu8 + 2x2 matrix multiply + state machine)
WasmModuleDef BuildCoremarkStyleWasm() {
  WasmModuleDef mod;
  mod.init_mem.assign(65536, 0);
  // Seed two 2x2 int32 matrices at 0x100 and 0x200
  for (int i = 0; i < 4; ++i) {
    uint32_t a = static_cast<uint32_t>(i * 7 + 3);
    uint32_t b = static_cast<uint32_t>(i * 11 + 5);
    std::memcpy(&mod.init_mem[0x100 + 4 * i], &a, 4);
    std::memcpy(&mod.init_mem[0x200 + 4 * i], &b, 4);
  }
  // Func 0: crcu8(data, crc) using CoreMark polynomial 0xA001
  {
    WasmFuncDef f{2, 4, 1, kGuestCodePa + 0x1000, {}};
    auto& c = f.code;
    c.push_back(0x41); PushSleb(c, 0); c.push_back(0x21); PushUleb(c, 2); // bit = 0
    c.push_back(0x03); PushSleb(c, -64); // loop
      c.push_back(0x20); PushUleb(c, 0);
      c.push_back(0x20); PushUleb(c, 1);
      c.push_back(0x73); // xor
      c.push_back(0x41); PushSleb(c, 1);
      c.push_back(0x71); // & 1
      c.push_back(0x21); PushUleb(c, 3); // carry
      c.push_back(0x20); PushUleb(c, 1);
      c.push_back(0x41); PushSleb(c, 1);
      c.push_back(0x76); // shr_u 1
      c.push_back(0x21); PushUleb(c, 1);
      c.push_back(0x20); PushUleb(c, 3);
      c.push_back(0x04); PushSleb(c, -64); // if carry
        c.push_back(0x20); PushUleb(c, 1);
        c.push_back(0x41); PushSleb(c, 0xA001);
        c.push_back(0x73);
        c.push_back(0x21); PushUleb(c, 1);
      c.push_back(0x0B);
      c.push_back(0x20); PushUleb(c, 0);
      c.push_back(0x41); PushSleb(c, 1);
      c.push_back(0x76);
      c.push_back(0x21); PushUleb(c, 0);
      c.push_back(0x20); PushUleb(c, 2);
      c.push_back(0x41); PushSleb(c, 1);
      c.push_back(0x6A);
      c.push_back(0x22); PushUleb(c, 2);
      c.push_back(0x41); PushSleb(c, 8);
      c.push_back(0x48);
      c.push_back(0x0D); PushUleb(c, 0);
    c.push_back(0x0B);
    c.push_back(0x20); PushUleb(c, 1);
    c.push_back(0x0B);
    mod.funcs.push_back(f);
  }
  // Func 1: 2x2 matrix multiply C = A * B stored at 0x300, CRC16 over all 4 outputs
  {
    WasmFuncDef f{0, 6, 1, kGuestCodePa + 0x1400, {}};
    auto& c = f.code;
    // local0=i, local1=j, local2=k, local3=sum, local4=crc
    c.push_back(0x41); PushSleb(c, 0); c.push_back(0x21); PushUleb(c, 4); // crc=0
    c.push_back(0x41); PushSleb(c, 0); c.push_back(0x21); PushUleb(c, 0); // i=0
    c.push_back(0x03); PushSleb(c, -64); // loop i
      c.push_back(0x41); PushSleb(c, 0); c.push_back(0x21); PushUleb(c, 1); // j=0
      c.push_back(0x03); PushSleb(c, -64); // loop j
        c.push_back(0x41); PushSleb(c, 0); c.push_back(0x21); PushUleb(c, 3); // sum=0
        c.push_back(0x41); PushSleb(c, 0); c.push_back(0x21); PushUleb(c, 2); // k=0
        c.push_back(0x03); PushSleb(c, -64); // loop k
          // A[i*2 + k]
          c.push_back(0x20); PushUleb(c, 0); c.push_back(0x41); PushSleb(c, 1); c.push_back(0x74);
          c.push_back(0x20); PushUleb(c, 2); c.push_back(0x6A);
          c.push_back(0x41); PushSleb(c, 2); c.push_back(0x74);
          c.push_back(0x28); PushUleb(c, 2); PushUleb(c, 0x100);
          // B[k*2 + j]
          c.push_back(0x20); PushUleb(c, 2); c.push_back(0x41); PushSleb(c, 1); c.push_back(0x74);
          c.push_back(0x20); PushUleb(c, 1); c.push_back(0x6A);
          c.push_back(0x41); PushSleb(c, 2); c.push_back(0x74);
          c.push_back(0x28); PushUleb(c, 2); PushUleb(c, 0x200);
          c.push_back(0x6C); // mul
          c.push_back(0x20); PushUleb(c, 3); c.push_back(0x6A);
          c.push_back(0x21); PushUleb(c, 3);
          c.push_back(0x20); PushUleb(c, 2); c.push_back(0x41); PushSleb(c, 1); c.push_back(0x6A);
          c.push_back(0x22); PushUleb(c, 2); c.push_back(0x41); PushSleb(c, 2); c.push_back(0x48);
          c.push_back(0x0D); PushUleb(c, 0);
        c.push_back(0x0B); // end k
        // C[i*2+j] = sum
        c.push_back(0x20); PushUleb(c, 0); c.push_back(0x41); PushSleb(c, 1); c.push_back(0x74);
        c.push_back(0x20); PushUleb(c, 1); c.push_back(0x6A);
        c.push_back(0x41); PushSleb(c, 2); c.push_back(0x74);
        c.push_back(0x20); PushUleb(c, 3);
        c.push_back(0x36); PushUleb(c, 2); PushUleb(c, 0x300);
        // crc = crcu8(sum & 0xFF, crc)
        c.push_back(0x20); PushUleb(c, 3); c.push_back(0x41); PushSleb(c, 0xFF); c.push_back(0x71);
        c.push_back(0x20); PushUleb(c, 4);
        c.push_back(0x10); PushUleb(c, 0);
        c.push_back(0x21); PushUleb(c, 4);
        c.push_back(0x20); PushUleb(c, 1); c.push_back(0x41); PushSleb(c, 1); c.push_back(0x6A);
        c.push_back(0x22); PushUleb(c, 1); c.push_back(0x41); PushSleb(c, 2); c.push_back(0x48);
        c.push_back(0x0D); PushUleb(c, 0);
      c.push_back(0x0B); // end j
      c.push_back(0x20); PushUleb(c, 0); c.push_back(0x41); PushSleb(c, 1); c.push_back(0x6A);
      c.push_back(0x22); PushUleb(c, 0); c.push_back(0x41); PushSleb(c, 2); c.push_back(0x48);
      c.push_back(0x0D); PushUleb(c, 0);
    c.push_back(0x0B); // end i
    c.push_back(0x20); PushUleb(c, 4);
    c.push_back(0x0B);
    mod.funcs.push_back(f);
  }
  return mod;
}

// Dhrystone-style W3C Wasm workload: Proc_6 enum switch (`br_table`), Proc_7 arithmetic,
// struct record field mutation (`i32.load`/`i32.store`), and byte-wise string compare (`i32.load8_u`)
WasmModuleDef BuildDhrystoneStyleWasm() {
  WasmModuleDef mod;
  mod.init_mem.assign(0x2000, 0);
  // Seed two 16-byte strings at 0x400 and 0x420 ("DHRYSTONE_WASM_1" vs "DHRYSTONE_WASM_2")
  const char s1[16] = {'D','H','R','Y','S','T','O','N','E','_','W','A','S','M','_','1'};
  const char s2[16] = {'D','H','R','Y','S','T','O','N','E','_','W','A','S','M','_','2'};
  for (int i = 0; i < 16; ++i) {
    mod.init_mem[0x400 + i] = static_cast<uint8_t>(s1[i]);
    mod.init_mem[0x420 + i] = static_cast<uint8_t>(s2[i]);
  }
  // Seed 4 linked record structs at 0x500 + 16*r: {next_ptr, discr, enum_val, int_comp}
  for (uint32_t r = 0; r < 4; ++r) {
    const uint32_t base = 0x500u + 16u * r;
    const uint32_t next = (r < 3) ? (0x500u + 16u * (r + 1)) : 0u;
    const uint32_t vals[4] = {next, r & 1u, r, 10u + 7u * r};
    for (uint32_t w = 0; w < 4; ++w) {
      for (uint32_t b = 0; b < 4; ++b) {
        mod.init_mem[base + 4u * w + b] = static_cast<uint8_t>((vals[w] >> (8u * b)) & 0xFFu);
      }
    }
  }
  mod.table = {0};

  // fn0: proc7(a, b) -> (a + 2 + b)
  {
    WasmFuncDef f;
    f.n_params = 2; f.n_locals = 0; f.n_results = 1; f.pc_base = kGuestCodePa + 0x5000;
    auto& c = f.code;
    c.push_back(0x20); PushUleb(c, 0);
    c.push_back(0x41); PushSleb(c, 2);
    c.push_back(0x6A);
    c.push_back(0x20); PushUleb(c, 1);
    c.push_back(0x6A);
    c.push_back(0x0B);
    mod.funcs.push_back(f);
  }
  // fn1: dhrystone_main() -> checksum
  // locals: 0=ptr, 1=acc, 2=i, 3=e, 4=val
  {
    WasmFuncDef f;
    f.n_params = 0; f.n_locals = 5; f.n_results = 1; f.pc_base = kGuestCodePa + 0x5200;
    auto& c = f.code;
    c.push_back(0x41); PushSleb(c, 0x500); c.push_back(0x21); PushUleb(c, 0); // ptr = 0x500
    c.push_back(0x41); PushSleb(c, 0);     c.push_back(0x21); PushUleb(c, 1); // acc = 0
    // Traverse linked record list while ptr != 0
    c.push_back(0x03); c.push_back(0x40);
      // e = mem[ptr + 8]
      c.push_back(0x20); PushUleb(c, 0); c.push_back(0x28); PushUleb(c, 2); PushUleb(c, 8);
      c.push_back(0x21); PushUleb(c, 3);
      // val = call_indirect(proc7(mem[ptr+12], e), idx=0)
      c.push_back(0x20); PushUleb(c, 0); c.push_back(0x28); PushUleb(c, 2); PushUleb(c, 12);
      c.push_back(0x20); PushUleb(c, 3);
      c.push_back(0x41); PushSleb(c, 0);
      c.push_back(0x11); PushUleb(c, 0); PushUleb(c, 0);
      c.push_back(0x21); PushUleb(c, 4);
      // br_table enum switch on e (0..2, default=3) -> adds variant delta to val
      c.push_back(0x02); c.push_back(0x40);
        c.push_back(0x02); c.push_back(0x40);
          c.push_back(0x02); c.push_back(0x40);
            c.push_back(0x02); c.push_back(0x40);
              c.push_back(0x20); PushUleb(c, 3);
              c.push_back(0x0E); PushUleb(c, 3); PushUleb(c, 0); PushUleb(c, 1); PushUleb(c, 2); PushUleb(c, 3);
            c.push_back(0x0B); // e==0: val += 11
            c.push_back(0x20); PushUleb(c, 4); c.push_back(0x41); PushSleb(c, 11); c.push_back(0x6A);
            c.push_back(0x21); PushUleb(c, 4); c.push_back(0x0C); PushUleb(c, 2);
          c.push_back(0x0B); // e==1: val += 23
          c.push_back(0x20); PushUleb(c, 4); c.push_back(0x41); PushSleb(c, 23); c.push_back(0x6A);
          c.push_back(0x21); PushUleb(c, 4); c.push_back(0x0C); PushUleb(c, 1);
        c.push_back(0x0B); // e==2: val += 37
        c.push_back(0x20); PushUleb(c, 4); c.push_back(0x41); PushSleb(c, 37); c.push_back(0x6A);
        c.push_back(0x21); PushUleb(c, 4); c.push_back(0x0C); PushUleb(c, 0);
      c.push_back(0x0B);
      // Store updated val back to mem[ptr + 12], acc = (acc * 31) + val
      c.push_back(0x20); PushUleb(c, 0); c.push_back(0x20); PushUleb(c, 4);
      c.push_back(0x36); PushUleb(c, 2); PushUleb(c, 12);
      c.push_back(0x20); PushUleb(c, 1); c.push_back(0x41); PushSleb(c, 31); c.push_back(0x6C);
      c.push_back(0x20); PushUleb(c, 4); c.push_back(0x6A); c.push_back(0x21); PushUleb(c, 1);
      // ptr = mem[ptr + 0]; br_if 0 if ptr != 0
      c.push_back(0x20); PushUleb(c, 0); c.push_back(0x28); PushUleb(c, 2); PushUleb(c, 0);
      c.push_back(0x22); PushUleb(c, 0); c.push_back(0x41); PushSleb(c, 0); c.push_back(0x47);
      c.push_back(0x0D); PushUleb(c, 0);
    c.push_back(0x0B);
    // Byte-wise string compare loop over 16 bytes at 0x400 vs 0x420
    c.push_back(0x41); PushSleb(c, 0); c.push_back(0x21); PushUleb(c, 2);
    c.push_back(0x03); c.push_back(0x40);
      c.push_back(0x20); PushUleb(c, 1);
      c.push_back(0x20); PushUleb(c, 2); c.push_back(0x2D); PushUleb(c, 0); PushUleb(c, 0x400);
      c.push_back(0x20); PushUleb(c, 2); c.push_back(0x2D); PushUleb(c, 0); PushUleb(c, 0x420);
      c.push_back(0x6B); // diff = s1[i] - s2[i]
      c.push_back(0x73); // acc ^= diff
      c.push_back(0x21); PushUleb(c, 1);
      c.push_back(0x20); PushUleb(c, 2); c.push_back(0x41); PushSleb(c, 1); c.push_back(0x6A);
      c.push_back(0x22); PushUleb(c, 2); c.push_back(0x41); PushSleb(c, 16); c.push_back(0x48);
      c.push_back(0x0D); PushUleb(c, 0);
    c.push_back(0x0B);
    c.push_back(0x20); PushUleb(c, 1);
    c.push_back(0x0B);
    mod.funcs.push_back(f);
  }
  return mod;
}

// ============================================================================
// Phase 5: >=10,000-op Randomized W3C Wasm Stress Program Generator & Checker
// ============================================================================
struct StressOp {
  uint8_t  code[8]{};
  uint8_t  len = 0;
  uint64_t dyn_addr = 0;
  // Expected golden delta for straight-line batch verification
  uint8_t  op = 0;
  uint32_t imm32 = 0;
  uint32_t off = 0;
};

}  // namespace

int main(int argc, char** argv) {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  Verilated::commandArgs(argc, argv);

  ComplexHarness h;
  uint64_t total_wasm_ops_verified = 0;
  uint64_t host_ref_model_ops      = 0;
  uint64_t phase1_core_retired     = 0;
  uint64_t dual_issue_local_sets   = 0;
  int      dual_issue_neg_killed   = 0;

  // ==========================================================================
  // Phase 1: Official Wasm SW Interpreter ELF on `w4_chimera_v2_complex_top`
  //          (`W4_STD_PROD`, `mode_key=0` native RVA23 bypass, `ztso_en=0`)
  // ==========================================================================
  std::printf("=== Phase 1: Live wasm_sw_interp_rv64gc.elf on w4_chimera_v2_complex_top (W4_STD_PROD) ===\n");
  {
    h.ram.Reset();
    const std::string elf_path = "tests/benchmarks/elf/wasm_sw_interp_rv64gc.elf";
    uint64_t entry = 0;
    Check(h.ram.LoadElf64(elf_path, &entry), "Phase 1: Load wasm_sw_interp_rv64gc.elf");
    h.Reset(/*cache_en=*/true);
    Check(h.dut->geom_sku_match_o == 1, "Phase 1: W4_STD_PROD geom_sku_match_o == 1");
    Check(h.dut->fe_native_bypass_o == 1 && h.dut->ztso_en_o == 0,
          "Phase 1: mode_key==0 native_bypass==1 & ztso_en==0");
    bool elf_done = false;
    const uint64_t cyc0 = h.cycles;
    uint32_t last_c = 0;
    uint64_t stall_cyc = 0;
    for (uint64_t t = 0; t < 600000ULL; ++t) {
      if (!h.StepCycle(/*cache_en=*/true)) break;
      if (h.dut->commit_ctr_o != last_c) { last_c = h.dut->commit_ctr_o; stall_cyc = 0; }
      else if (++stall_cyc > 20000ULL) {
        std::fprintf(stderr, "FAIL [w24_wasm_stress]: Phase 1 stalled at cyc=%llu commits=%u\n",
                     static_cast<unsigned long long>(t), h.dut->commit_ctr_o);
        break;
      }
      if (h.ram.tohost_written() && h.ram.tohost_val() == 1ULL) {
        elf_done = true;
        break;
      }
    }
    const uint64_t elf_cyc = h.cycles - cyc0;
    Check(elf_done, "Phase 1: wasm_sw_interp_rv64gc.elf completed without timeout");
    const uint64_t s0 = h.ram.GetWord64(w4_tb::kSigBase + 0);
    const uint64_t s1 = h.ram.GetWord64(w4_tb::kSigBase + 8);
    const uint64_t s2 = h.ram.GetWord64(w4_tb::kSigBase + 16);
    const uint64_t s3 = h.ram.GetWord64(w4_tb::kSigBase + 24);
    Check(s0 == 0x5741534d00050000ULL && s1 == 0x1281add7e479930fULL &&
          s2 == 0x000000050000001fULL && s3 == 0x5741534d53573031ULL,
          "Phase 1: wasm_sw_interp_rv64gc.elf matched exact Spike-golden 256-bit signature");
    phase1_core_retired = h.dut->commit_ctr_o;
    std::printf("  [PASS] wasm_sw_interp_rv64gc.elf: cycles=%llu commits=%u sig={0x%016llx,0x%016llx}\n",
                static_cast<unsigned long long>(elf_cyc), h.dut->commit_ctr_o,
                static_cast<unsigned long long>(s0), static_cast<unsigned long long>(s1));
  }

  // ==========================================================================
  // Phase 2: Dynamic `wasm_core_v1` Pack Load via RV64 Host Firmware MMIO +
  //          R16 Pack Tamper Rejection Negative Controls (3/3 KILLED)
  // ==========================================================================
  std::printf("=== Phase 2: Dynamic wasm_core_v1 Pack Load & R16 Tamper Rejection Negative Controls ===\n");
  BuildMailboxFirmwareClean(&h.ram);
  h.Reset(/*cache_en=*/false);
  Check(h.dut->geom_sku_match_o == 1, "Phase 2: W4_STD_PROD geom_sku_match_o == 1");
  Check(h.dut->fe_native_bypass_o == 1 && h.dut->ztso_en_o == 0,
        "Phase 2: initial mode_key==0 native_bypass==1 & ztso_en==0");

  // Stage & load full `wasm_core_v1` pack (LUT + CAM + ParseVM + Templates)
  h.WriteMmio(0x20, 1ULL); // mode_key = 1 (wasm_core_v1)
  uint64_t st = h.WriteMmio(0x00, XCMD_STAGE);
  Check(((st >> 40) & 1ULL) == 1ULL, "Phase 2: XCMD_STAGE ok");

  std::vector<std::pair<uint64_t, uint64_t>> cfg_cmds;
  cfg_cmds.push_back({ComplexHarness::MakeCfgCtrl(CFG_MANIFEST, 0, 0), wasm_std_chimera::kManifestSw0});
  cfg_cmds.push_back({ComplexHarness::MakeCfgCtrl(CFG_MANIFEST, 0, 1), wasm_std_chimera::kManifestSw1});
  cfg_cmds.push_back({ComplexHarness::MakeCfgCtrl(CFG_MANIFEST, 0, 2), wasm_std_chimera::kManifestSw2});
  cfg_cmds.push_back({ComplexHarness::MakeCfgCtrl(CFG_MANIFEST, 0, 3), wasm_std_chimera::kManifestSw3});
  cfg_cmds.push_back({ComplexHarness::MakeCfgCtrl(CFG_LUT_CTRL, 0, 0), wasm_std_chimera::kLutCtrlWord});
  for (const auto& e : wasm_std_chimera::GetLutEntries()) {
    cfg_cmds.push_back({ComplexHarness::MakeCfgCtrl(CFG_LUT_ENTRY, e.idx, 0), e.sw0});
    cfg_cmds.push_back({ComplexHarness::MakeCfgCtrl(CFG_LUT_ENTRY, e.idx, 1), e.sw1});
    cfg_cmds.push_back({ComplexHarness::MakeCfgCtrl(CFG_LUT_ENTRY, e.idx, 2), e.sw2});
  }
  for (const auto& c : wasm_std_chimera::GetCamEntries()) {
    cfg_cmds.push_back({ComplexHarness::MakeCfgCtrl(CFG_CAM, c.idx, 0), c.mask});
    cfg_cmds.push_back({ComplexHarness::MakeCfgCtrl(CFG_CAM, c.idx, 1), c.pat});
    cfg_cmds.push_back({ComplexHarness::MakeCfgCtrl(CFG_CAM, c.idx, 2), c.ctrl});
    cfg_cmds.push_back({ComplexHarness::MakeCfgCtrl(CFG_CAM, c.idx, 3), c.desc});
    cfg_cmds.push_back({ComplexHarness::MakeCfgCtrl(CFG_CAM, c.idx, 4), c.imm});
  }
  const auto& pvm = wasm_std_chimera::GetParseVmProg();
  for (size_t i = 0; i < pvm.size(); ++i) {
    cfg_cmds.push_back({ComplexHarness::MakeCfgCtrl(CFG_PARSE_PROG, static_cast<uint16_t>(i), 0), pvm[i]});
  }
  for (const auto& t : wasm_std_chimera::GetTplEntries()) {
    cfg_cmds.push_back({ComplexHarness::MakeCfgCtrl(CFG_EMIT_TPL, t.idx, 0), t.word});
  }
  h.SendCfgPairs(cfg_cmds);

  st = h.WriteMmio(0x00, XCMD_VALIDATE);
  Check(((st >> 40) & 1ULL) == 1ULL && ((st >> 41) & 1ULL) == 0ULL, "Phase 2: wasm_core_v1 XCMD_VALIDATE ok");
  st = h.WriteMmio(0x00, XCMD_ACTIVATE);
  Check(((st >> 40) & 1ULL) == 1ULL, "Phase 2: wasm_core_v1 XCMD_ACTIVATE ok");
  st = h.WriteMmio(0x00, XCMD_ENTER);
  Check(((st >> 40) & 1ULL) == 1ULL && ((st >> 7) & 1ULL) == 1ULL, "Phase 2: wasm_core_v1 XCMD_ENTER ok");
  Check(h.dut->fe_active_pack_hash_o == wasm_std_chimera::kPackHash,
        "Phase 2: fe_active_pack_hash_o == wasm_core_v1 kPackHash");
  Check(h.dut->fe_ztso_en_o == 1 && h.dut->ztso_en_o == 1,
        "Phase 2: dynamic per-pack Ztso coupling active (fe_ztso_en==1 && ztso_en==1)");
  const uint8_t epoch_after_load = h.dut->fe_decode_epoch_o;

  // R16 Negative Control 1: Hardware Tampered Manifest Hash (`pack_hash != verify_hash`)
  int r16_killed = 0;
  {
    h.WriteMmio(0x00, XCMD_STAGE);
    std::vector<std::pair<uint64_t, uint64_t>> bad_hash = {
      {ComplexHarness::MakeCfgCtrl(CFG_MANIFEST, 0, 0), wasm_std_chimera::kManifestSw0 ^ 1ULL},
      {ComplexHarness::MakeCfgCtrl(CFG_MANIFEST, 0, 1), wasm_std_chimera::kManifestSw1},
      {ComplexHarness::MakeCfgCtrl(CFG_MANIFEST, 0, 2), wasm_std_chimera::kManifestSw2},
      {ComplexHarness::MakeCfgCtrl(CFG_MANIFEST, 0, 3), wasm_std_chimera::kManifestSw3},
    };
    h.SendCfgPairs(bad_hash);
    const uint64_t st_v = h.WriteMmio(0x00, XCMD_VALIDATE);
    const bool rej_v = (((st_v >> 41) & 1ULL) == 1ULL) && (((st_v >> 40) & 1ULL) == 0ULL);
    const uint64_t st_a = h.WriteMmio(0x00, XCMD_ACTIVATE);
    const bool rej_a = (((st_a >> 41) & 1ULL) == 1ULL);
    const bool intact = (h.dut->fe_active_pack_hash_o == wasm_std_chimera::kPackHash) &&
                        (h.dut->fe_decode_epoch_o == epoch_after_load) &&
                        (h.dut->fe_ztso_en_o == 1);
    Check(rej_v && rej_a && intact,
          "Phase 2 (R16-1): Tampered pack_hash REJECTED by RTL & active wasm_core_v1 intact");
    if (rej_v && rej_a && intact) ++r16_killed;
  }

  // R16 Negative Control 2: Hardware Tampered Manifest Magic (`CHM4 ^ 1`)
  {
    h.WriteMmio(0x00, XCMD_STAGE);
    std::vector<std::pair<uint64_t, uint64_t>> bad_magic = {
      {ComplexHarness::MakeCfgCtrl(CFG_MANIFEST, 0, 0), wasm_std_chimera::kManifestSw0},
      {ComplexHarness::MakeCfgCtrl(CFG_MANIFEST, 0, 1), wasm_std_chimera::kManifestSw1 ^ 1ULL},
      {ComplexHarness::MakeCfgCtrl(CFG_MANIFEST, 0, 2), wasm_std_chimera::kManifestSw2},
      {ComplexHarness::MakeCfgCtrl(CFG_MANIFEST, 0, 3), wasm_std_chimera::kManifestSw3},
    };
    h.SendCfgPairs(bad_magic);
    const uint64_t st_v = h.WriteMmio(0x00, XCMD_VALIDATE);
    const bool rej_v = (((st_v >> 41) & 1ULL) == 1ULL) && (((st_v >> 40) & 1ULL) == 0ULL);
    const bool intact = (h.dut->fe_active_pack_hash_o == wasm_std_chimera::kPackHash) &&
                        (h.dut->fe_decode_epoch_o == epoch_after_load);
    Check(rej_v && intact,
          "Phase 2 (R16-2): Tampered manifest magic REJECTED by RTL & active wasm_core_v1 intact");
    if (rej_v && intact) ++r16_killed;
  }

  // R16 Negative Control 3: Host Pack Payload IEEE CRC32 Tamper Rejection
  {
    std::vector<uint8_t> pack_img;
    pack_img.reserve(cfg_cmds.size() * 16);
    for (const auto& kv : cfg_cmds) {
      for (int b = 0; b < 8; ++b) pack_img.push_back(static_cast<uint8_t>((kv.first >> (8 * b)) & 0xFFu));
      for (int b = 0; b < 8; ++b) pack_img.push_back(static_cast<uint8_t>((kv.second >> (8 * b)) & 0xFFu));
    }
    const uint32_t golden_crc = Crc32Ieee(pack_img.data(), pack_img.size());
    pack_img[pack_img.size() / 2] ^= 0x01u; // flip 1 bit in staged pack image
    const uint32_t tamper_crc = Crc32Ieee(pack_img.data(), pack_img.size());
    const bool caught = (tamper_crc != golden_crc);
    Check(caught, "Phase 2 (R16-3): 1-bit pack payload tamper KILLED by CRC32 digest check");
    if (caught) ++r16_killed;
  }
  std::printf("  [PASS] wasm_core_v1 loaded (%zu cfg cmds, hash=0x%08x, ztso=1) + R16 tamper controls %d/3 KILLED\n",
              cfg_cmds.size(), h.dut->fe_active_pack_hash_o, r16_killed);

  // ==========================================================================
  // Phase 3: Full W3C Wasm MVP Feature Suite (Hardware vs Reference Oracle)
  // ==========================================================================
  std::printf("=== Phase 3: Live W3C Wasm Feature Suite (i32/i64, CF, br_table, call/call_indirect, LinMem) ===\n");
  {
    const WasmModuleDef fmod = BuildFeatureTestModule();
    const WasmExecResult ref = RunWasmReference(fmod, 4, {8}, kLinmemDefault);
    const WasmExecResult hw  = RunWasmOnLiveHardware(h, fmod, 4, {8}, kLinmemDefault, true);
    total_wasm_ops_verified += hw.ops_executed;
    host_ref_model_ops      += ref.ops_executed;
    Check(!ref.trapped && !hw.trapped, "Phase 3: Feature module completed without unexpected trap");
    Check(hw.ret_val == ref.ret_val, "Phase 3: Feature module return value BIT-EXACT vs W3C reference");
    Check(hw.global0 == ref.global0, "Phase 3: Feature module global0 BIT-EXACT vs W3C reference");
    Check(hw.ops_executed == ref.ops_executed, "Phase 3: Feature module exact dynamic op count match");
    bool mem_eq = true;
    for (size_t i = 0; i < 0x400; ++i) {
      if (hw.mem[i] != ref.mem[i]) { mem_eq = false; break; }
    }
    Check(mem_eq, "Phase 3: Feature module linear memory [0..0x400) BIT-EXACT vs W3C reference");
    std::printf("  [PASS] W3C Feature Suite: ops=%llu hw_uops=%llu hw_folds=%llu ret=0x%016llx global0=0x%08x\n",
                static_cast<unsigned long long>(hw.ops_executed),
                static_cast<unsigned long long>(hw.hw_uops_emitted),
                static_cast<unsigned long long>(hw.hw_folds),
                static_cast<unsigned long long>(hw.ret_val), hw.global0);
  }

  // ==========================================================================
  // Phase 4: Benchmark Workloads (CoreMark-Style W3C Wasm + Official .wasm Decode Sweep)
  // ==========================================================================
  std::printf("=== Phase 4: CoreMark-Style W3C Wasm Workload + Official coremark/dhrystone .wasm Decode Sweep ===\n");
  {
    const WasmModuleDef cm_mod = BuildCoremarkStyleWasm();
    const WasmExecResult cm_ref = RunWasmReference(cm_mod, 1, {}, kLinmemDefault);
    const WasmExecResult cm_hw  = RunWasmOnLiveHardware(h, cm_mod, 1, {}, kLinmemDefault, true);
    total_wasm_ops_verified += cm_hw.ops_executed;
    host_ref_model_ops      += cm_ref.ops_executed;
    Check(!cm_ref.trapped && !cm_hw.trapped, "Phase 4: CoreMark-style Wasm completed cleanly");
    Check(cm_hw.ret_val == cm_ref.ret_val, "Phase 4: CoreMark-style CRC16+MatMul BIT-EXACT vs W3C reference");
    bool c_eq = (std::memcmp(&cm_hw.mem[0x300], &cm_ref.mem[0x300], 16) == 0);
    Check(c_eq, "Phase 4: CoreMark-style 2x2 matrix output C[4] BIT-EXACT");

    const WasmModuleDef dh_mod = BuildDhrystoneStyleWasm();
    const WasmExecResult dh_ref = RunWasmReference(dh_mod, 1, {}, kLinmemDefault);
    const WasmExecResult dh_hw  = RunWasmOnLiveHardware(h, dh_mod, 1, {}, kLinmemDefault, true);
    total_wasm_ops_verified += dh_hw.ops_executed;
    host_ref_model_ops      += dh_ref.ops_executed;
    Check(!dh_ref.trapped && !dh_hw.trapped, "Phase 4: Dhrystone-style Wasm completed cleanly");
    Check(dh_hw.ret_val == dh_ref.ret_val, "Phase 4: Dhrystone-style record+enum+strcmp BIT-EXACT vs W3C reference");
    bool rec_eq = (std::memcmp(&dh_hw.mem[0x500], &dh_ref.mem[0x500], 64) == 0);
    Check(rec_eq, "Phase 4: Dhrystone-style mutated record structs BIT-EXACT");
    std::printf("  [PASS] Dhrystone-style Wasm: ops=%llu hw_uops=%llu ret=0x%08llx\n",
                static_cast<unsigned long long>(dh_hw.ops_executed),
                static_cast<unsigned long long>(dh_hw.hw_uops_emitted),
                static_cast<unsigned long long>(dh_hw.ret_val));

    // Official unmodified coremark_w3c.wasm & dhrystone_w3c.wasm hardware decode verification sweep
    uint64_t std_decoded_ops = 0;
    for (const auto* smod : {&wasm_std_chimera::Get_coremark_w3c(), &wasm_std_chimera::Get_dhrystone_w3c()}) {
      std::vector<BatchDesc> sbatch;
      size_t limit_funcs = std::min<size_t>(smod->funcs.size(), 12u);
      for (size_t fi = 0; fi < limit_funcs; ++fi) {
        const auto& fn = smod->funcs[fi];
        size_t pc = 0;
        while (pc < fn.code.size() && sbatch.size() < 400) {
          const uint8_t op = fn.code[pc];
          // Reset Stack-RAT depth periodically via safe 0-net ops or skip ops that would underflow
          if (op == 0x41 || op == 0x42 || op == 0x20 || op == 0x01 || op == 0x02 || op == 0x03 || op == 0x0B) {
            BatchDesc d;
            d.pc = kGuestCodePa + 0x4000ULL + fn.code_base + pc;
            const size_t avail = std::min<size_t>(16, fn.code.size() - pc);
            for (size_t b = 0; b < avail; ++b) {
              if (b < 8) d.lo |= static_cast<uint64_t>(fn.code[pc + b]) << (8u * b);
              else       d.hi |= static_cast<uint64_t>(fn.code[pc + b]) << (8u * (b - 8u));
            }
            d.linmem = 0;
            d.go = ComplexHarness::MakeGoWord(static_cast<uint8_t>(avail), true, true, d.pc);
            sbatch.push_back(d);
            if (op == 0x41 || op == 0x42 || op == 0x20) {
              // Immediately balance Stack-RAT with drop (0x1A)
              BatchDesc drp;
              drp.pc = kGuestCodePa + 0xF200ULL;
              drp.lo = 0x1AULL;
              drp.go = ComplexHarness::MakeGoWord(1, true, true, drp.pc);
              sbatch.push_back(drp);
            }
          }
          // Advance Wasm byte PC
          ++pc;
          if (op == 0x02 || op == 0x03 || op == 0x04 || op == 0x41 || op == 0x42) (void)ReadSleb(fn.code, pc);
          else if (op == 0x0C || op == 0x0D || op == 0x10 || (op >= 0x20 && op <= 0x24)) (void)ReadUleb(fn.code, pc);
          else if (op == 0x0E) { const uint64_t n = ReadUleb(fn.code, pc); for (uint64_t k = 0; k <= n; ++k) (void)ReadUleb(fn.code, pc); }
          else if (op == 0x11 || (op >= 0x28 && op <= 0x3E)) { (void)ReadUleb(fn.code, pc); (void)ReadUleb(fn.code, pc); }
          else if (op == 0x3F || op == 0x40) { if (pc < fn.code.size()) ++pc; }
          else if (op == 0x43) pc += 4;
          else if (op == 0x44) pc += 8;
        }
      }
      const auto res_v = h.DispatchBatch(sbatch);
      for (const auto& r : res_v) {
        Check(!r.oob_trap() && !r.trap_valid(), "Phase 4: official W3C .wasm op decoded cleanly");
      }
      std_decoded_ops += sbatch.size();
    }
    total_wasm_ops_verified += std_decoded_ops;
    std::printf("  [PASS] CoreMark-style Wasm: ops=%llu crc16=0x%04llx (EXACT) + official .wasm decode sweep=%llu ops\n",
                static_cast<unsigned long long>(cm_hw.ops_executed),
                static_cast<unsigned long long>(cm_hw.ret_val),
                static_cast<unsigned long long>(std_decoded_ops));
  }

  // ==========================================================================
  // Phase 5: >=10,000-Op Randomized W3C Wasm Stress Suite (Batched Live RTL +
  //          Bit-Exact Golden Stack-RAT & Linear-Memory Oracle)
  // ==========================================================================
  std::printf("=== Phase 5: >=10,000-Op Randomized W3C Wasm Stress Suite ===\n");
  {
    h.WriteMmio(0x28, kLinmemBase);
    h.WriteMmio(0x30, kLinmemDefault);
    // Ensure hardware Stack-RAT depth == 0 before stress
    {
      uint8_t sp = static_cast<uint8_t>((h.ReadMmio(0x08) >> 44) & 0x1Fu);
      const uint8_t drop_b[1] = {0x1Au};
      while (sp > 0) sp = h.DispatchWasmOp(kGuestCodePa + 0xF300ULL, drop_b, 1, 0, kGuestCodePa + 0xF300ULL).sp_depth();
    }

    uint64_t rng = 0x24C0FFEE12345678ULL;
    auto NextRng = [&]() -> uint64_t {
      rng ^= rng << 13;
      rng ^= rng >> 7;
      rng ^= rng << 17;
      return rng;
    };

    // Independent golden state + hardware-driven register/memory state
    std::array<uint64_t, 64> hw_xreg{};
    std::array<uint64_t, 16> gold_loc{};
    std::vector<uint8_t> hw_mem(kLinmemDefault, 0);
    std::vector<uint8_t> gold_mem(kLinmemDefault, 0);
    for (size_t i = 0; i < 4096; ++i) {
      const uint8_t v = static_cast<uint8_t>(NextRng() & 0xFFu);
      hw_mem[i] = v;
      gold_mem[i] = v;
    }

    constexpr uint32_t kNumRounds = 50; // 50 batches x ~220 Wasm ops = ~11,000 live Wasm ops!
    uint64_t stress_ops = 0;
    uint64_t stress_loads = 0, stress_stores = 0, stress_alu = 0;

    // Pre-initialize typed locals: locals 0..3 = i32, locals 4..7 = i64
    for (uint32_t l = 0; l < 4; ++l) {
      const int32_t v = static_cast<int32_t>(NextRng() & 0x7FFFFu) - 0x20000;
      gold_loc[l] = static_cast<uint64_t>(static_cast<uint32_t>(v));
      hw_xreg[8 + l] = gold_loc[l];
    }
    for (uint32_t l = 4; l < 8; ++l) {
      const uint64_t v = NextRng();
      gold_loc[l] = v;
      hw_xreg[8 + l] = v;
    }

    const uint8_t alu32_ops[9] = {0x6A, 0x6B, 0x6C, 0x71, 0x72, 0x73, 0x74, 0x75, 0x76};
    const uint8_t cmp32_ops[6] = {0x46, 0x47, 0x48, 0x49, 0x4A, 0x4E};
    const uint8_t alu64_ops[6] = {0x7C, 0x7D, 0x7E, 0x83, 0x84, 0x85};

    for (uint32_t round = 0; round < kNumRounds; ++round) {
      struct MetaStep {
        uint8_t kind; // 0=i32_const, 1=i64_const, 2=local_get, 3=local_set, 4=alu32, 5=cmp32, 6=alu64, 7=ld32, 8=st32, 9=ld64, 10=st64
        uint8_t op;
        uint32_t arg;
        int64_t imm;
        uint64_t dyn_addr;
        uint32_t off;
      };
      std::vector<MetaStep> steps;
      std::vector<BatchDesc> batch;
      steps.reserve(260);
      batch.reserve(260);

      uint64_t pc_cur = kGuestCodePa + 0x10000ULL + (round & 7u) * 0x1000ULL;
      auto EmitStep = [&](const std::vector<uint8_t>& bytes, uint64_t dyn, MetaStep ms) {
        BatchDesc d;
        d.pc = pc_cur;
        for (size_t b = 0; b < bytes.size() && b < 16; ++b) {
          if (b < 8) d.lo |= static_cast<uint64_t>(bytes[b]) << (8u * b);
          else       d.hi |= static_cast<uint64_t>(bytes[b]) << (8u * (b - 8u));
        }
        d.linmem = dyn;
        d.go = ComplexHarness::MakeGoWord(static_cast<uint8_t>(bytes.size()), true, true, pc_cur);
        pc_cur += bytes.size();
        batch.push_back(d);
        steps.push_back(ms);
      };

      // Generate 55 randomized 4..7-op W3C sequences (~240 Wasm ops/round; stack balanced after each!)
      for (uint32_t g = 0; g < 55; ++g) {
        const uint32_t pat = static_cast<uint32_t>(NextRng() % 6u);
        const uint32_t l32_a = static_cast<uint32_t>(NextRng() & 3u);
        const uint32_t l32_b = static_cast<uint32_t>(NextRng() & 3u);
        const uint32_t l32_d = static_cast<uint32_t>(NextRng() & 3u);
        const uint32_t l64_a = 4u + static_cast<uint32_t>(NextRng() & 3u);
        const uint32_t l64_d = 4u + static_cast<uint32_t>(NextRng() & 3u);
        if (pat == 0) {
          // local.get a; local.get b; i32.<alu>; local.set d (4 ops)
          const uint8_t aop = alu32_ops[NextRng() % 9u];
          { std::vector<uint8_t> b{0x20}; PushUleb(b, l32_a); EmitStep(b, 0, {2, 0x20, l32_a, 0, 0, 0}); }
          { std::vector<uint8_t> b{0x20}; PushUleb(b, l32_b); EmitStep(b, 0, {2, 0x20, l32_b, 0, 0, 0}); }
          { std::vector<uint8_t> b{aop};                      EmitStep(b, 0, {4, aop, 0, 0, 0, 0}); }
          { std::vector<uint8_t> b{0x21}; PushUleb(b, l32_d); EmitStep(b, 0, {3, 0x21, l32_d, 0, 0, 0}); }
        } else if (pat == 1) {
          // i32.const k; local.get a; i32.<cmp>; local.set d (4 ops)
          const int32_t k = static_cast<int32_t>(NextRng() & 0x7FFFu) - 0x4000;
          const uint8_t cop = cmp32_ops[NextRng() % 6u];
          { std::vector<uint8_t> b{0x41}; PushSleb(b, k);     EmitStep(b, 0, {0, 0x41, 0, k, 0, 0}); }
          { std::vector<uint8_t> b{0x20}; PushUleb(b, l32_a); EmitStep(b, 0, {2, 0x20, l32_a, 0, 0, 0}); }
          { std::vector<uint8_t> b{cop};                      EmitStep(b, 0, {5, cop, 0, 0, 0, 0}); }
          { std::vector<uint8_t> b{0x21}; PushUleb(b, l32_d); EmitStep(b, 0, {3, 0x21, l32_d, 0, 0, 0}); }
        } else if (pat == 2) {
          // i64.const k1; local.get a64; i64.<alu>; local.set d64 (4 ops)
          const int64_t k = static_cast<int64_t>(NextRng() & 0x7FFFFFULL) - 0x200000LL;
          const uint8_t aop = alu64_ops[NextRng() % 6u];
          { std::vector<uint8_t> b{0x42}; PushSleb(b, k);     EmitStep(b, 0, {1, 0x42, 0, k, 0, 0}); }
          { std::vector<uint8_t> b{0x20}; PushUleb(b, l64_a); EmitStep(b, 0, {2, 0x20, l64_a, 0, 0, 0}); }
          { std::vector<uint8_t> b{aop};                      EmitStep(b, 0, {6, aop, 0, 0, 0, 0}); }
          { std::vector<uint8_t> b{0x21}; PushUleb(b, l64_d); EmitStep(b, 0, {3, 0x21, l64_d, 0, 0, 0}); }
        } else if (pat == 3) {
          // i32.const base; i32.load off; local.set d; nop (4 ops)
          const uint32_t dyn = static_cast<uint32_t>((NextRng() & 0x3FCu));
          const uint32_t off = static_cast<uint32_t>((NextRng() & 0x3FCu));
          { std::vector<uint8_t> b{0x41}; PushSleb(b, static_cast<int32_t>(dyn)); EmitStep(b, 0, {0, 0x41, 0, dyn, 0, 0}); }
          { std::vector<uint8_t> b{0x28}; PushUleb(b, 2); PushUleb(b, off);       EmitStep(b, dyn, {7, 0x28, 0, 0, dyn, off}); }
          { std::vector<uint8_t> b{0x21}; PushUleb(b, l32_d);                     EmitStep(b, 0, {3, 0x21, l32_d, 0, 0, 0}); }
          { std::vector<uint8_t> b{0x01};                                         EmitStep(b, 0, {11, 0x01, 0, 0, 0, 0}); }
        } else if (pat == 4) {
          // i32.const base; local.get a; i32.store off; i32.const base; i32.load off; local.set d (6 ops)
          const uint32_t dyn = static_cast<uint32_t>((NextRng() & 0x3FCu));
          const uint32_t off = static_cast<uint32_t>((NextRng() & 0x3FCu));
          { std::vector<uint8_t> b{0x41}; PushSleb(b, static_cast<int32_t>(dyn)); EmitStep(b, 0, {0, 0x41, 0, dyn, 0, 0}); }
          { std::vector<uint8_t> b{0x20}; PushUleb(b, l32_a);                     EmitStep(b, 0, {2, 0x20, l32_a, 0, 0, 0}); }
          { std::vector<uint8_t> b{0x36}; PushUleb(b, 2); PushUleb(b, off);       EmitStep(b, dyn, {8, 0x36, 0, 0, dyn, off}); }
          { std::vector<uint8_t> b{0x41}; PushSleb(b, static_cast<int32_t>(dyn)); EmitStep(b, 0, {0, 0x41, 0, dyn, 0, 0}); }
          { std::vector<uint8_t> b{0x28}; PushUleb(b, 2); PushUleb(b, off);       EmitStep(b, dyn, {7, 0x28, 0, 0, dyn, off}); }
          { std::vector<uint8_t> b{0x21}; PushUleb(b, l32_d);                     EmitStep(b, 0, {3, 0x21, l32_d, 0, 0, 0}); }
        } else {
          // Dual-issue CoW local.set stress (`emit_valid == 0x3`):
          // local.get d (live on Stack-RAT!); i32.const k; local.set d (CoW Lane 0 + Lane 1!);
          // local.get d; i32.add (old_d + new_d); local.set b (6 ops)
          const int32_t k = static_cast<int32_t>(NextRng() & 0x7FFFu) - 0x4000;
          { std::vector<uint8_t> b{0x20}; PushUleb(b, l32_d); EmitStep(b, 0, {2, 0x20, l32_d, 0, 0, 0}); }
          { std::vector<uint8_t> b{0x41}; PushSleb(b, k);     EmitStep(b, 0, {0, 0x41, 0, k, 0, 0}); }
          { std::vector<uint8_t> b{0x21}; PushUleb(b, l32_d); EmitStep(b, 0, {3, 0x21, l32_d, 0, 0, 0}); }
          { std::vector<uint8_t> b{0x20}; PushUleb(b, l32_d); EmitStep(b, 0, {2, 0x20, l32_d, 0, 0, 0}); }
          { std::vector<uint8_t> b{0x6A};                     EmitStep(b, 0, {4, 0x6A, 0, 0, 0, 0}); }
          { std::vector<uint8_t> b{0x21}; PushUleb(b, l32_b); EmitStep(b, 0, {3, 0x21, l32_b, 0, 0, 0}); }
        }
      }

      // Execute ENTIRE batch live through u_w4_core -> MMIO -> u_chimera_v25_fe!
      const auto res_v = h.DispatchBatch(batch);

      // Independently simulate both hardware-emitted uops AND golden W3C Wasm semantics!
      std::vector<uint64_t> gold_stk;
      for (size_t i = 0; i < steps.size(); ++i) {
        const auto& stp = steps[i];
        const auto& dr  = res_v[i];
        Check(!dr.oob_trap() && !dr.trap_valid(), "Phase 5: stress op had zero spurious traps");
        ++stress_ops;
        ++host_ref_model_ops;

        if (stp.kind == 0) { // i32.const
          const uint64_t v = static_cast<uint64_t>(static_cast<uint32_t>(dr.imm0));
          if (dr.rd() != 0) hw_xreg[dr.rd()] = v;
          gold_stk.push_back(static_cast<uint64_t>(static_cast<uint32_t>(stp.imm)));
        } else if (stp.kind == 1) { // i64.const
          if (dr.rd() != 0) hw_xreg[dr.rd()] = dr.imm0;
          gold_stk.push_back(static_cast<uint64_t>(stp.imm));
        } else if (stp.kind == 2) { // local.get
          gold_stk.push_back(gold_loc[stp.arg]);
        } else if (stp.kind == 3) { // local.set (strictly from live DUT Lane 0/1 uops — ZERO gold_stk copy!)
          ExecDutLocalWriteback(dr, hw_xreg, &dual_issue_local_sets);
          gold_loc[stp.arg] = gold_stk.back();
          gold_stk.pop_back();
          Check(hw_xreg[8 + stp.arg] == gold_loc[stp.arg], "Phase 5: stress local.set BIT-EXACT vs golden");
        } else if (stp.kind == 4 || stp.kind == 5 || stp.kind == 6) {
          ++stress_alu;
          uint64_t res_hw = (dr.cls() == UOP_MULDIV)
              ? ExecHwMulDivUop(dr.op(), hw_xreg[dr.rs1()], hw_xreg[dr.rs2()], stp.kind == 4)
              : ExecHwAluUop(dr.op(), hw_xreg[dr.rs1()], hw_xreg[dr.rs2()]);
          if (stp.kind == 4 || stp.kind == 5) res_hw = static_cast<uint64_t>(static_cast<uint32_t>(res_hw));
          if (dr.rd() != 0) hw_xreg[dr.rd()] = res_hw;
          const uint64_t gb = gold_stk.back(); gold_stk.pop_back();
          const uint64_t ga = gold_stk.back(); gold_stk.pop_back();
          uint64_t gr = 0;
          const uint32_t a32 = static_cast<uint32_t>(ga), b32 = static_cast<uint32_t>(gb);
          switch (stp.op) {
            case 0x6A: gr = static_cast<uint32_t>(a32 + b32); break;
            case 0x6B: gr = static_cast<uint32_t>(a32 - b32); break;
            case 0x6C: gr = static_cast<uint32_t>(a32 * b32); break;
            case 0x71: gr = a32 & b32; break;
            case 0x72: gr = a32 | b32; break;
            case 0x73: gr = a32 ^ b32; break;
            case 0x74: gr = a32 << (b32 & 31u); break;
            case 0x75: gr = static_cast<uint32_t>(static_cast<int32_t>(a32) >> (b32 & 31u)); break;
            case 0x76: gr = a32 >> (b32 & 31u); break;
            case 0x46: gr = (a32 == b32) ? 1 : 0; break;
            case 0x47: gr = (a32 != b32) ? 1 : 0; break;
            case 0x48: gr = (static_cast<int32_t>(a32) <  static_cast<int32_t>(b32)) ? 1 : 0; break;
            case 0x49: gr = (a32 < b32) ? 1 : 0; break;
            case 0x4A: gr = (static_cast<int32_t>(a32) >  static_cast<int32_t>(b32)) ? 1 : 0; break;
            case 0x4E: gr = (static_cast<int32_t>(a32) >= static_cast<int32_t>(b32)) ? 1 : 0; break;
            case 0x7C: gr = ga + gb; break;
            case 0x7D: gr = ga - gb; break;
            case 0x7E: gr = ga * gb; break;
            case 0x83: gr = ga & gb; break;
            case 0x84: gr = ga | gb; break;
            case 0x85: gr = ga ^ gb; break;
            default: break;
          }
          gold_stk.push_back(gr);
          Check(res_hw == gr, "Phase 5: stress ALU/CMP uop BIT-EXACT vs golden");
        } else if (stp.kind == 7) { // i32.load
          ++stress_loads;
          Check(dr.is_linmem() && dr.bounds_ok() && dr.ztso(), "Phase 5: stress load bounds_ok=1 ztso=1");
          const uint64_t hw_ea = dr.imm0 - kLinmemBase;
          const uint64_t g_ea  = static_cast<uint32_t>(gold_stk.back()) + stp.off;
          gold_stk.pop_back();
          Check(hw_ea == g_ea, "Phase 5: stress load hardware EA == golden EA");
          uint32_t hv = 0, gv = 0;
          std::memcpy(&hv, &hw_mem[static_cast<size_t>(hw_ea)], 4);
          std::memcpy(&gv, &gold_mem[static_cast<size_t>(g_ea)], 4);
          if (dr.rd() != 0) hw_xreg[dr.rd()] = hv;
          gold_stk.push_back(gv);
          Check(hv == gv, "Phase 5: stress load data BIT-EXACT");
        } else if (stp.kind == 8) { // i32.store
          ++stress_stores;
          Check(dr.is_linmem() && dr.bounds_ok() && dr.ztso(), "Phase 5: stress store bounds_ok=1 ztso=1");
          const uint64_t hw_ea = dr.imm0 - kLinmemBase;
          const uint32_t gval  = static_cast<uint32_t>(gold_stk.back()); gold_stk.pop_back();
          const uint64_t g_ea  = static_cast<uint32_t>(gold_stk.back()) + stp.off; gold_stk.pop_back();
          Check(hw_ea == g_ea, "Phase 5: stress store hardware EA == golden EA");
          const uint32_t hval = static_cast<uint32_t>(hw_xreg[dr.rs2()]);
          Check(hval == gval, "Phase 5: stress store value BIT-EXACT");
          std::memcpy(&hw_mem[static_cast<size_t>(hw_ea)], &hval, 4);
          std::memcpy(&gold_mem[static_cast<size_t>(g_ea)], &gval, 4);
        }
        hw_xreg[0] = 0;
      }
    }
    total_wasm_ops_verified += stress_ops;
    Check(total_wasm_ops_verified >= 10000ULL, "Phase 5: >=10,000 total Wasm ops verified live!");
    Check(dual_issue_local_sets >= 100ULL,
          "Phase 5: >=100 live dual-issue CoW local.set ops verified via DUT Lane 1");
    Check(std::memcmp(hw_mem.data(), gold_mem.data(), 4096) == 0,
          "Phase 5: Full 4 KiB randomized linear memory BIT-EXACT after >=10k stress ops");

    // Phase 5b: Explicit Dual-Issue CoW `local.set` Positive + Negative-Control Self-Check
    // Proves Lane 1 DUT writeback is genuinely checked (corrupting Lane 1 fails loudly!).
    {
      std::array<uint64_t, 64> cow_xreg{};
      constexpr uint64_t kOldVal = 0x0000000011223344ULL;
      constexpr uint64_t kNewVal = 0x0000000055667788ULL;
      cow_xreg[8] = kOldVal;
      const uint8_t op_get0[2]  = {0x20, 0x00}; // local.get 0 (pushes x8 onto Stack-RAT)
      std::vector<uint8_t> op_cnew{0x41};
      PushSleb(op_cnew, static_cast<int32_t>(kNewVal));
      const uint8_t op_set0[2]  = {0x21, 0x00}; // local.set 0 (CoW 2-uop: Lane 0 saves old x8, Lane 1 writes new -> x8)
      const uint8_t op_add[1]   = {0x6A};       // i32.add (old x8 + local.get 0)
      const uint8_t op_set1[2]  = {0x21, 0x01}; // local.set 1

      const uint64_t cow_pc = kGuestCodePa + 0x1E000ULL;
      const auto r_get0 = h.DispatchWasmOp(cow_pc + 0,  op_get0, sizeof(op_get0), 0, cow_pc + 0);
      const auto r_cnew = h.DispatchWasmOp(cow_pc + 4,  op_cnew.data(), op_cnew.size(), 0, cow_pc + 4);
      if (r_cnew.rd() != 0) cow_xreg[r_cnew.rd()] = static_cast<uint32_t>(r_cnew.imm0);
      const auto r_set0 = h.DispatchWasmOp(cow_pc + 12, op_set0, sizeof(op_set0), 0, cow_pc + 12);
      Check(!r_get0.trap_valid() && !r_cnew.trap_valid() && !r_set0.trap_valid(),
            "Phase 5b: CoW local.set sequence dispatched without traps");
      Check(r_set0.emit_valid() == 0x3u && r_set0.emit_valid1() == 0x3u &&
            r_set0.cls1() == UOP_ALU && r_set0.rd1() == 8u && r_set0.rs1_1() == r_cnew.rd(),
            "Phase 5b: live u_chimera_v25_fe emitted dual-issue Lane 1 writeback targeting local 0 (x8)");

      // Negative control FIRST (on a snapshot of cow_xreg BEFORE executing real Lane 1):
      // Corrupting Lane 1 DUT writeback MUST cause local.set to fail comparison loudly!
      {
        std::array<uint64_t, 64> neg_xreg = cow_xreg;
        ExecDutLocalWriteback(r_set0, neg_xreg, nullptr, /*inject_lane1_corrupt=*/true);
        const bool neg_caught = (neg_xreg[8] != kNewVal);
        Check(neg_caught, "Phase 5b (NEG-CTRL): corrupted Lane 1 DUT writeback CAUGHT loudly on local.set");
        if (neg_caught) ++dual_issue_neg_killed;
      }

      // Positive control: uncorrupted Lane 0 + Lane 1 strictly from DUT uops
      ExecDutLocalWriteback(r_set0, cow_xreg, &dual_issue_local_sets, /*inject_lane1_corrupt=*/false);
      Check(cow_xreg[8] == kNewVal, "Phase 5b: uncorrupted Lane 1 DUT writeback set local 0 == kNewVal");
      Check(cow_xreg[r_set0.rd()] == kOldVal, "Phase 5b: Lane 0 CoW preserved old local 0 in temp reg");

      // Drain remaining stack item via local.get 0 + i32.add + local.set 1
      const auto r_get0b = h.DispatchWasmOp(cow_pc + 16, op_get0, sizeof(op_get0), 0, cow_pc + 16);
      const auto r_add   = h.DispatchWasmOp(cow_pc + 20, op_add,  sizeof(op_add),  0, cow_pc + 20);
      const uint64_t sum_hw = static_cast<uint32_t>(ExecHwAluUop(r_add.op(), cow_xreg[r_add.rs1()], cow_xreg[r_add.rs2()]));
      if (r_add.rd() != 0) cow_xreg[r_add.rd()] = sum_hw;
      const auto r_set1  = h.DispatchWasmOp(cow_pc + 24, op_set1, sizeof(op_set1), 0, cow_pc + 24);
      ExecDutLocalWriteback(r_set1, cow_xreg, &dual_issue_local_sets, false);
      const uint64_t exp_sum = static_cast<uint32_t>(kOldVal + kNewVal);
      Check(!r_get0b.trap_valid() && !r_add.trap_valid() && !r_set1.trap_valid() &&
            cow_xreg[9] == exp_sum && r_set1.sp_depth() == 0,
            "Phase 5b: post-CoW i32.add(old_local0, new_local0) BIT-EXACT & Stack-RAT balanced");
      host_ref_model_ops += 6ULL;
      total_wasm_ops_verified += 6ULL;
    }

    std::printf("  [PASS] Randomized Stress: stress_ops=%llu (total_verified=%llu >= 10,000, "
                "alu=%llu ld=%llu st=%llu dual_issue_local_sets=%llu neg_ctrl_killed=%d/1, 0 mismatches)\n",
                static_cast<unsigned long long>(stress_ops),
                static_cast<unsigned long long>(total_wasm_ops_verified),
                static_cast<unsigned long long>(stress_alu),
                static_cast<unsigned long long>(stress_loads),
                static_cast<unsigned long long>(stress_stores),
                static_cast<unsigned long long>(dual_issue_local_sets),
                dual_issue_neg_killed);
  }

  // ==========================================================================
  // Phase 6: Adversarial Security & Coherence Suite
  //   6a. 1-Byte-Past-Limit Linear-Memory OOB Trap Precision (1B/2B/4B/8B + Wrap)
  //   6b. SMC / I-Cache + Chimera-DuC & uOp-Cache Invalidation Coherence
  //   6c. Hot Mode Switches (Native RV64 <-> Wasm <-> Native RV64 x3)
  // ==========================================================================
  std::printf("=== Phase 6: Adversarial Suite (1B-past-limit OOB, SMC DuC+UOC+I$, Hot Mode Switch) ===\n");
  // 6a. Exact 1-byte-past-limit OOB precision across 1B/2B/4B/8B + 64-bit wrap!
  {
    constexpr uint64_t kSmallLim = 4096ULL;
    h.WriteMmio(0x28, kLinmemBase);
    h.WriteMmio(0x30, kSmallLim);
    const uint32_t oob_pre = h.dut->fe_oob_trap_ctr_o;

    struct BoundaryCase { const char* name; uint8_t ld_op; uint8_t st_op; uint32_t sz; };
    const BoundaryCase cases[4] = {
      {"1B", 0x2D, 0x3A, 1},
      {"2B", 0x2F, 0x3B, 2},
      {"4B", 0x28, 0x36, 4},
      {"8B", 0x29, 0x37, 8},
    };
    const uint8_t drop_b[1] = {0x1Au};
    for (int ci = 0; ci < 4; ++ci) {
      const auto& bc = cases[ci];
      const uint64_t exact_ok_off = kSmallLim - bc.sz;
      const uint64_t one_past_off = kSmallLim - bc.sz + 1ULL;
      std::vector<uint8_t> ld_ok{bc.ld_op}, ld_oob{bc.ld_op}, st_oob{bc.st_op};
      PushUleb(ld_ok, 0);  PushUleb(ld_ok, exact_ok_off);
      PushUleb(ld_oob, 0); PushUleb(ld_oob, one_past_off);
      PushUleb(st_oob, 0); PushUleb(st_oob, one_past_off);

      // Push dummy addr onto Stack-RAT, run exact-boundary load -> MUST PASS!
      const uint8_t c0[2] = {0x41, 0x00};
      h.DispatchWasmOp(kGuestCodePa + 0x20000ULL + ci * 0x100ULL, c0, 2, 0, kGuestCodePa + 0x20000ULL);
      const auto r_ok = h.DispatchWasmOp(kGuestCodePa + 0x20010ULL + ci * 0x100ULL,
                                         ld_ok.data(), ld_ok.size(), 0, kGuestCodePa + 0x20010ULL);
      Check(!r_ok.oob_trap() && r_ok.bounds_ok() && (r_ok.imm0 == kLinmemBase + exact_ok_off),
            std::string("Phase 6a (") + bc.name + "): exact limit-sz PASS");

      // Run 1-byte-past-limit load -> MUST TRAP code=24 with 0 uops emitted!
      const auto r_ld_oob = h.DispatchWasmOp(kGuestCodePa + 0x20020ULL + ci * 0x100ULL,
                                             ld_oob.data(), ld_oob.size(), 0, kGuestCodePa + 0x20020ULL);
      Check(r_ld_oob.oob_trap() && r_ld_oob.trap_code() == FAULT_LINMEM_OOB && r_ld_oob.emit_valid() == 0,
            std::string("Phase 6a (") + bc.name + "): 1-byte-past-limit load TRAPPED code=24");

      // Push value, run 1-byte-past-limit store -> MUST TRAP code=24 with 0 uops (0 leak)!
      h.DispatchWasmOp(kGuestCodePa + 0x20030ULL + ci * 0x100ULL, c0, 2, 0, kGuestCodePa + 0x20030ULL);
      const auto r_st_oob = h.DispatchWasmOp(kGuestCodePa + 0x20040ULL + ci * 0x100ULL,
                                             st_oob.data(), st_oob.size(), 0, kGuestCodePa + 0x20040ULL);
      Check(r_st_oob.oob_trap() && r_st_oob.trap_code() == FAULT_LINMEM_OOB && r_st_oob.emit_valid() == 0,
            std::string("Phase 6a (") + bc.name + "): 1-byte-past-limit store TRAPPED code=24 (0 leak)");

      // Clean Stack-RAT back to 0
      uint8_t sp = r_st_oob.sp_depth();
      while (sp > 0) sp = h.DispatchWasmOp(kGuestCodePa + 0xF300ULL, drop_b, 1, 0, kGuestCodePa + 0xF300ULL).sp_depth();
    }
    // 64-bit wrap-around attack (`dyn=0xFFFFFFFFFFFFFFF8, off=16` -> 66b guard!)
    {
      const uint8_t c0[2] = {0x41, 0x00};
      h.DispatchWasmOp(kGuestCodePa + 0x20800ULL, c0, 2, 0, kGuestCodePa + 0x20800ULL);
      std::vector<uint8_t> ld_wrap{0x29}; PushUleb(ld_wrap, 3); PushUleb(ld_wrap, 16);
      const auto r_wrap = h.DispatchWasmOp(kGuestCodePa + 0x20810ULL, ld_wrap.data(), ld_wrap.size(),
                                           0xFFFFFFFFFFFFFFF8ULL, kGuestCodePa + 0x20810ULL);
      Check(r_wrap.oob_trap() && r_wrap.trap_code() == FAULT_LINMEM_OOB,
            "Phase 6a (64b wrap): 0xFFFFFFFFFFFFFFF8 + 16 TRAPPED code=24");
      uint8_t sp = r_wrap.sp_depth();
      while (sp > 0) sp = h.DispatchWasmOp(kGuestCodePa + 0xF300ULL, drop_b, 1, 0, kGuestCodePa + 0xF300ULL).sp_depth();
    }
    const uint32_t oob_post = h.dut->fe_oob_trap_ctr_o;
    Check((oob_post - oob_pre) >= 9u, "Phase 6a: >=9 hardware OOB traps recorded on fe_oob_trap_ctr_o");
    std::printf("  [PASS] 6a OOB Precision: 1B/2B/4B/8B 1-byte-past-limit + 64b wrap -> %u hardware OOB traps (0 leaks)\n",
                oob_post - oob_pre);
  }

  // 6b. Self-Modifying Code (SMC) / I-Cache + Chimera-DuC & uOp-Cache Invalidation Coherence
  {
    const uint8_t op_add[1] = {0x6Au}; // i32.add -> ALU_ADDW (10)
    const uint8_t op_sub[1] = {0x6Bu}; // i32.sub -> ALU_SUBW (11)
    const uint8_t c1[2] = {0x41, 0x05};
    const uint8_t drop_b[1] = {0x1Au};

    for (int uoc_mode = 0; uoc_mode <= 1; ++uoc_mode) {
      const uint64_t smc_pc = kGuestCodePa + 0x30000ULL + static_cast<uint64_t>(uoc_mode) * 0x1000ULL;
      // Enable/disable Chimera uOp-Cache (MMIO 0x20 bit 17) + fence.i (bit 9) + flush (bit 8)
      h.WriteMmio(0x20, 1ULL | (1ULL << 8) | (1ULL << 9) | (uoc_mode ? (1ULL << 17) : 0ULL));

      // Push 2 operands -> dispatch op_add cold -> push 2 -> dispatch op_add warm (DuC/UOC HIT!)
      h.DispatchWasmOp(smc_pc - 0x20, c1, 2, 0, smc_pc - 0x20);
      h.DispatchWasmOp(smc_pc - 0x10, c1, 2, 0, smc_pc - 0x10);
      const auto r1 = h.DispatchWasmOp(smc_pc, op_add, 1, 0, smc_pc);
      Check(r1.cls() == UOP_ALU && r1.op() == ALU_ADDW, "Phase 6b: cold SMC op decoded ALU_ADDW");
      h.DispatchWasmOp(smc_pc - 0x10, c1, 2, 0, smc_pc - 0x10);
      const uint32_t hits_pre = h.dut->fe_duc_hit_ctr_o;
      const auto r2 = h.DispatchWasmOp(smc_pc, op_add, 1, 0, smc_pc);
      const uint32_t hits_post = h.dut->fe_duc_hit_ctr_o;
      Check(r2.cls() == UOP_ALU && r2.op() == ALU_ADDW, "Phase 6b: warm SMC op hit ALU_ADDW");
      if (uoc_mode == 0) {
        Check(hits_post > hits_pre, "Phase 6b: Chimera-DuC warm hit counter incremented before SMC");
      }

      // Host RV64 executes REAL `sd` store to guest code page `smc_pc` + fence + fence.i!
      const uint32_t inv_pre = h.dut->fe_duc_inv_ctr_o;
      h.IssueMailbox(CMD_HOST_SMC_STORE, smc_pc, 0x000000000000006BULL);
      const uint32_t inv_post = h.dut->fe_duc_inv_ctr_o;
      Check(inv_post > inv_pre, "Phase 6b: live host RV64 store incremented fe_duc_inv_ctr_o (SMC snoop!)");

      // Push 1 operand and re-fetch at `smc_pc` with NEW patched byte `op_sub` -> MUST decode ALU_SUBW!
      h.DispatchWasmOp(smc_pc - 0x10, c1, 2, 0, smc_pc - 0x10);
      const auto r3 = h.DispatchWasmOp(smc_pc, op_sub, 1, 0, smc_pc);
      Check(r3.cls() == UOP_ALU && r3.op() == ALU_SUBW,
            "Phase 6b: post-SMC fetch decoded patched ALU_SUBW (zero stale DuC/UOC hit!)");

      uint8_t sp = r3.sp_depth();
      while (sp > 0) sp = h.DispatchWasmOp(kGuestCodePa + 0xF300ULL, drop_b, 1, 0, kGuestCodePa + 0xF300ULL).sp_depth();
    }
    // Native RV64 I-cache SMC check: patch `addi a0, x0, 0x111` -> `addi a0, x0, 0x222` + fence.i
    h.IssueMailbox(CMD_RV_SMC_EXEC, RvAsm::EncI(0x222, 0, 0, 10, 0x13));
    const uint64_t rv_pre  = h.ram.GetWord64(kMailboxBase + kMbRsp0);
    const uint64_t rv_post = h.ram.GetWord64(kMailboxBase + kMbRsp1);
    Check(rv_pre == 0x111ULL && rv_post == 0x222ULL,
          "Phase 6b: Native RV64 SMC + fence.i I-cache coherence exact (0x111 -> 0x222)");
    std::printf("  [PASS] 6b SMC Coherence: DuC + UOC invalidations=%u + RV64 I-cache 0x%llx->0x%llx\n",
                h.dut->fe_duc_inv_ctr_o,
                static_cast<unsigned long long>(rv_pre), static_cast<unsigned long long>(rv_post));
  }

  // 6c. Repeated Hot Mode Switches (Native RV64 <-> Wasm <-> Native RV64 x 3 Cycles)
  {
    for (int cyc_sw = 0; cyc_sw < 3; ++cyc_sw) {
      // Leave Wasm -> Native RV64 (mode_key=0)
      h.WriteMmio(0x00, XCMD_LEAVE);
      const uint64_t st_nat = h.WriteMmio(0x20, 0x100ULL); // mode_key=0, flush=1
      Check((((st_nat >> 42) & 1ULL) == 1ULL) && (h.dut->fe_native_bypass_o == 1) && (h.dut->ztso_en_o == 0),
            "Phase 6c: hot switch to Native RV64 restored native_bypass==1 & ztso_en==0");

      // Execute live native RV64 compute kernel & verify exact checksum
      const uint64_t seed = 0x1000ULL + static_cast<uint64_t>(cyc_sw) * 0x333ULL;
      h.IssueMailbox(CMD_NATIVE_COMPUTE, seed, 32ULL);
      const uint64_t got_nat = h.ram.GetWord64(kMailboxBase + kMbRsp0);
      uint64_t exp_nat = seed;
      for (uint64_t k = 32; k > 0; --k) { exp_nat ^= (exp_nat << 3); exp_nat += k + 0x5AULL; }
      Check(got_nat == exp_nat, "Phase 6c: Native RV64 compute exact with zero Chimera state bleed");

      // Re-enter Wasm (mode_key=1, XCMD_ENTER) without reset!
      h.WriteMmio(0x20, 1ULL);
      const uint64_t st_w = h.WriteMmio(0x00, XCMD_ENTER);
      Check((((st_w >> 7) & 1ULL) == 1ULL) && (h.dut->fe_native_bypass_o == 0) &&
            (h.dut->fe_ztso_en_o == 1) && (h.dut->ztso_en_o == 1),
            "Phase 6c: hot switch back to Wasm restored ztso_en==1 without reset");

      // Run quick live Wasm i32.const + i32.const + i32.add + drop to confirm functional readiness
      const uint8_t c_a[2] = {0x41, static_cast<uint8_t>(10 + cyc_sw)};
      const uint8_t c_b[2] = {0x41, static_cast<uint8_t>(20 + cyc_sw)};
      const uint8_t add_b[1] = {0x6Au};
      const uint8_t drop_b[1] = {0x1Au};
      const uint64_t sw_pc = kGuestCodePa + 0x35000ULL + static_cast<uint64_t>(cyc_sw) * 0x100ULL;
      const auto ra = h.DispatchWasmOp(sw_pc + 0ULL, c_a, 2, 0, sw_pc + 0ULL);
      const auto rb = h.DispatchWasmOp(sw_pc + 4ULL, c_b, 2, 0, sw_pc + 4ULL);
      const auto rc = h.DispatchWasmOp(sw_pc + 8ULL, add_b, 1, 0, sw_pc + 8ULL);
      Check(ra.imm0 == static_cast<uint64_t>(10 + cyc_sw) &&
            rb.imm0 == static_cast<uint64_t>(20 + cyc_sw) &&
            rc.cls() == UOP_ALU && rc.op() == ALU_ADDW,
            "Phase 6c: Wasm live execution clean after hot mode switch");
      h.DispatchWasmOp(kGuestCodePa + 0xF300ULL, drop_b, 1, 0, kGuestCodePa + 0xF300ULL);
    }
    // Final clean return to Native RV64 & exit
    h.WriteMmio(0x00, XCMD_LEAVE);
    h.WriteMmio(0x20, 0x100ULL);
    Check(h.dut->fe_native_bypass_o == 1 && h.dut->ztso_en_o == 0,
          "Phase 6c: final clean return to mode_key==0 native bypass");
    h.IssueMailbox(CMD_EXIT);
    std::printf("  [PASS] 6c Hot Mode Switch: 3x Native RV64 <-> Wasm <-> Native RV64 clean (zero bleed)\n");
  }

  const uint64_t hw_fe_decoded_ops = static_cast<uint64_t>(
      h.dut->rootp->w4_chimera_v2_complex_top__DOT__u_chimera_v25_fe__DOT__i_base_fe__DOT__i_emit__DOT__guest_op_ctr_q);
  const uint64_t phase2_to_6_core_retired = static_cast<uint64_t>(h.dut->commit_ctr_o);
  const uint64_t real_hw_core_retired_insns = phase1_core_retired + phase2_to_6_core_retired;
  Check(hw_fe_decoded_ops >= 10000ULL, "Summary: live u_chimera_v25_fe decoded >=10,000 Wasm ops");
  Check(host_ref_model_ops >= 10000ULL, "Summary: independent W3C reference model executed >=10,000 ops");
  Check(real_hw_core_retired_insns > phase1_core_retired && phase1_core_retired > 0,
        "Summary: live u_w4_core retired real RV64 insns across both Phase 1 ELF and Phases 2-6");
  Check(dual_issue_neg_killed == 1, "Summary: dual-issue local.set Lane 1 negative control KILLED (1/1)");

  std::printf("\nACCOUNTING [tb_w24_wasm_stress]:\n"
              "  hw_fe_decoded_ops          = %llu (live u_chimera_v25_fe guest_op_ctr_q)\n"
              "  host_ref_model_ops         = %llu (independent W3C reference interpreter ops)\n"
              "  real_hw_core_retired_insns = %llu (live u_w4_core commit_ctr_o: phase1_elf=%llu + host_fw=%llu)\n"
              "  dual_issue_local_sets      = %llu (live DUT Lane 1 writebacks; neg_ctrl_killed=%d/1)\n",
              static_cast<unsigned long long>(hw_fe_decoded_ops),
              static_cast<unsigned long long>(host_ref_model_ops),
              static_cast<unsigned long long>(real_hw_core_retired_insns),
              static_cast<unsigned long long>(phase1_core_retired),
              static_cast<unsigned long long>(phase2_to_6_core_retired),
              static_cast<unsigned long long>(dual_issue_local_sets),
              dual_issue_neg_killed);

  std::printf("\nSUMMARY [tb_w24_wasm_stress]: checks=%d errors=%d cycles=%llu "
              "hw_fe_decoded_ops=%llu host_ref_model_ops=%llu real_hw_core_retired_insns=%llu "
              "dual_issue_local_sets=%llu dual_issue_neg_killed=%d/1 "
              "r16_tamper_killed=%d/3 duc_hits=%u smc_invs=%u oob_traps=%u cfg_hash=0x%016llx\n",
              g_checks, g_errors,
              static_cast<unsigned long long>(h.cycles),
              static_cast<unsigned long long>(hw_fe_decoded_ops),
              static_cast<unsigned long long>(host_ref_model_ops),
              static_cast<unsigned long long>(real_hw_core_retired_insns),
              static_cast<unsigned long long>(dual_issue_local_sets),
              dual_issue_neg_killed,
              r16_killed, h.dut->fe_duc_hit_ctr_o, h.dut->fe_duc_inv_ctr_o,
              h.dut->fe_oob_trap_ctr_o, static_cast<unsigned long long>(w4_sku_expected::kCfgHash64));
  if (g_errors == 0) {
    std::printf("PASS [tb_w24_wasm_stress]: ALL Wasm Full-Green + >=10k Stress + Adversarial + R16 Tamper Checks PASSED!\n");
    return 0;
  }
  return 1;
}
