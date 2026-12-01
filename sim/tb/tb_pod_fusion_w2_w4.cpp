// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_pod_fusion_w2_w4.cpp -- Wave 15B-1 Live Dual-Pod Verification & Speedup
// Benchmark Harness (`W2 Pod`: 2xW1 <-> W2 & `W4 Pod`: 2xW2 <-> W4).
//
// Verifies BOTH `u_pod_w2` (`BASE_WIDTH = 1`) and `u_pod_w4` (`BASE_WIDTH = 2`)
// live in Verilator against an independent C++ RV64IM golden reference oracle:
//   Suite 1: Power-of-2 width scaling (1<->2, 2<->4) & cooperative protocol
//            rejection (missing sw_coop_ack, ASID mismatch) + L0 Flash-Inv.
//   Suite 2: Split-mode independent dual-hart execution + 16-round live SWMR
//            cross-slice coherence ping-pong + external coherent DMA write.
//   Suite 3: Dynamic mid-program SPLIT -> FUSE -> SPLIT -> FUSE + async
//            fault_or_irq_i recovery with 100% bit-exact PC & x0..x31 restore.
//   Suite 4: Joint cross-slice `pod_lsq_bridge` stress: SD->LD/LW/LH/LB/LBU,
//            coalesced SW+SW->LD, intra-bundle SD->LD, & partial-overlap stall.
//   Suite 5: Live fused-mode speedup benchmark (`1xW2 vs 1xW1` >= 1.45x;
//            `1xW4 vs 1xW2` >= 1.50x) + `pod_steer_c` co-steering ablation
//            (`pod_steer_en_i=1` vs `0`) + dual-bank `pa[6]` Tile-L0 hits
//            with 100% bit-exact register and RAM equivalence vs oracle.
// ============================================================================

#include <array>
#include <cinttypes>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <iomanip>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

#include "Vtb_pod_fusion_w2_w4_top.h"
#include "verilated.h"

namespace {

constexpr uint64_t RAM_BASE = 0x0000000080000000ULL;
constexpr size_t   RAM_SIZE = 65536;  // 64 KiB unified instruction + data RAM

// Standard RV64IM instruction encoders
inline uint32_t enc_r(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return ((f7 & 0x7FU) << 25) | ((rs2 & 0x1FU) << 20) | ((rs1 & 0x1FU) << 15) |
         ((f3 & 0x7U) << 12) | ((rd & 0x1FU) << 7) | (op & 0x7FU);
}
inline uint32_t enc_i(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return ((static_cast<uint32_t>(imm) & 0xFFFU) << 20) | ((rs1 & 0x1FU) << 15) |
         ((f3 & 0x7U) << 12) | ((rd & 0x1FU) << 7) | (op & 0x7FU);
}
inline uint32_t enc_s(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) {
  uint32_t u = static_cast<uint32_t>(imm);
  return (((u >> 5) & 0x7FU) << 25) | ((rs2 & 0x1FU) << 20) | ((rs1 & 0x1FU) << 15) |
         ((f3 & 0x7U) << 12) | ((u & 0x1FU) << 7) | (op & 0x7FU);
}
inline uint32_t enc_b(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3) {
  uint32_t u = static_cast<uint32_t>(imm);
  return (((u >> 12) & 0x1U) << 31) | (((u >> 5) & 0x3FU) << 25) | ((rs2 & 0x1FU) << 20) |
         ((rs1 & 0x1FU) << 15) | ((f3 & 0x7U) << 12) | (((u >> 1) & 0xFU) << 8) |
         (((u >> 11) & 0x1U) << 7) | 0x63U;
}
inline uint32_t enc_u(uint32_t imm20, uint32_t rd, uint32_t op) {
  return (imm20 & 0xFFFFF000U) | ((rd & 0x1FU) << 7) | (op & 0x7FU);
}
inline uint32_t enc_j(int32_t imm, uint32_t rd) {
  uint32_t u = static_cast<uint32_t>(imm);
  return (((u >> 20) & 0x1U) << 31) | (((u >> 1) & 0x3FFU) << 21) | (((u >> 11) & 0x1U) << 20) |
         (((u >> 12) & 0xFFU) << 12) | ((rd & 0x1FU) << 7) | 0x6FU;
}

// Convenience RV64IM mnemonics
[[maybe_unused]] inline uint32_t ADDI(uint32_t rd, uint32_t rs1, int32_t imm) { return enc_i(imm, rs1, 0, rd, 0x13); }
[[maybe_unused]] inline uint32_t XORI(uint32_t rd, uint32_t rs1, int32_t imm) { return enc_i(imm, rs1, 4, rd, 0x13); }
[[maybe_unused]] inline uint32_t ORI(uint32_t rd, uint32_t rs1, int32_t imm)  { return enc_i(imm, rs1, 6, rd, 0x13); }
[[maybe_unused]] inline uint32_t ANDI(uint32_t rd, uint32_t rs1, int32_t imm) { return enc_i(imm, rs1, 7, rd, 0x13); }
[[maybe_unused]] inline uint32_t SLLI(uint32_t rd, uint32_t rs1, uint32_t sh) { return enc_i(static_cast<int32_t>(sh & 0x3F), rs1, 1, rd, 0x13); }
[[maybe_unused]] inline uint32_t SRLI(uint32_t rd, uint32_t rs1, uint32_t sh) { return enc_i(static_cast<int32_t>(sh & 0x3F), rs1, 5, rd, 0x13); }
[[maybe_unused]] inline uint32_t ADD(uint32_t rd, uint32_t rs1, uint32_t rs2) { return enc_r(0x00, rs2, rs1, 0, rd, 0x33); }
[[maybe_unused]] inline uint32_t SUB(uint32_t rd, uint32_t rs1, uint32_t rs2) { return enc_r(0x20, rs2, rs1, 0, rd, 0x33); }
[[maybe_unused]] inline uint32_t XOR(uint32_t rd, uint32_t rs1, uint32_t rs2) { return enc_r(0x00, rs2, rs1, 4, rd, 0x33); }
[[maybe_unused]] inline uint32_t OR(uint32_t rd, uint32_t rs1, uint32_t rs2)  { return enc_r(0x00, rs2, rs1, 6, rd, 0x33); }
[[maybe_unused]] inline uint32_t AND(uint32_t rd, uint32_t rs1, uint32_t rs2) { return enc_r(0x00, rs2, rs1, 7, rd, 0x33); }
[[maybe_unused]] inline uint32_t MUL(uint32_t rd, uint32_t rs1, uint32_t rs2) { return enc_r(0x01, rs2, rs1, 0, rd, 0x33); }
[[maybe_unused]] inline uint32_t LUI(uint32_t rd, uint32_t imm20_shifted)     { return enc_u(imm20_shifted, rd, 0x37); }
[[maybe_unused]] inline uint32_t LB(uint32_t rd, uint32_t rs1, int32_t imm)   { return enc_i(imm, rs1, 0, rd, 0x03); }
[[maybe_unused]] inline uint32_t LH(uint32_t rd, uint32_t rs1, int32_t imm)   { return enc_i(imm, rs1, 1, rd, 0x03); }
[[maybe_unused]] inline uint32_t LW(uint32_t rd, uint32_t rs1, int32_t imm)   { return enc_i(imm, rs1, 2, rd, 0x03); }
[[maybe_unused]] inline uint32_t LD(uint32_t rd, uint32_t rs1, int32_t imm)   { return enc_i(imm, rs1, 3, rd, 0x03); }
[[maybe_unused]] inline uint32_t LBU(uint32_t rd, uint32_t rs1, int32_t imm)  { return enc_i(imm, rs1, 4, rd, 0x03); }
[[maybe_unused]] inline uint32_t LHU(uint32_t rd, uint32_t rs1, int32_t imm)  { return enc_i(imm, rs1, 5, rd, 0x03); }
[[maybe_unused]] inline uint32_t LWU(uint32_t rd, uint32_t rs1, int32_t imm)  { return enc_i(imm, rs1, 6, rd, 0x03); }
[[maybe_unused]] inline uint32_t SB(uint32_t rs2, uint32_t rs1, int32_t imm)  { return enc_s(imm, rs2, rs1, 0, 0x23); }
[[maybe_unused]] inline uint32_t SH(uint32_t rs2, uint32_t rs1, int32_t imm)  { return enc_s(imm, rs2, rs1, 1, 0x23); }
[[maybe_unused]] inline uint32_t SW(uint32_t rs2, uint32_t rs1, int32_t imm)  { return enc_s(imm, rs2, rs1, 2, 0x23); }
[[maybe_unused]] inline uint32_t SD(uint32_t rs2, uint32_t rs1, int32_t imm)  { return enc_s(imm, rs2, rs1, 3, 0x23); }
[[maybe_unused]] inline uint32_t BEQ(uint32_t rs1, uint32_t rs2, int32_t off) { return enc_b(off, rs2, rs1, 0); }
[[maybe_unused]] inline uint32_t BNE(uint32_t rs1, uint32_t rs2, int32_t off) { return enc_b(off, rs2, rs1, 1); }
[[maybe_unused]] inline uint32_t BLT(uint32_t rs1, uint32_t rs2, int32_t off) { return enc_b(off, rs2, rs1, 4); }
[[maybe_unused]] inline uint32_t BGE(uint32_t rs1, uint32_t rs2, int32_t off) { return enc_b(off, rs2, rs1, 5); }
[[maybe_unused]] inline uint32_t JAL(uint32_t rd, int32_t off)                { return enc_j(off, rd); }
[[maybe_unused]] inline uint32_t FENCE()                                      { return 0x0FF0000FU; }
[[maybe_unused]] inline uint32_t CSRR_MHARTID(uint32_t rd)                    { return enc_i(0xF14, 0, 2, rd, 0x73); }
[[maybe_unused]] inline uint32_t NOP()                                        { return ADDI(0, 0, 0); }
[[maybe_unused]] inline uint32_t HALT()                                       { return 0x0000006FU; }

// Load unsigned 32-bit value (e.g. 0x00000000_8000xxxx physical RAM address) into rd
void emit_li32(std::vector<uint32_t>& code, uint32_t rd, uint32_t val) {
  uint32_t hi = (val + 0x800U) & 0xFFFFF000U;
  int32_t  lo = static_cast<int32_t>(val - hi);
  code.push_back(LUI(rd, hi));
  if (lo != 0) code.push_back(ADDI(rd, rd, lo));
  if ((val & 0x80000000U) != 0U) {
    // Zero-extend bit 31 in RV64I so 0x8000_xxxx is 64'h0000_0000_8000_xxxx
    code.push_back(SLLI(rd, rd, 32));
    code.push_back(SRLI(rd, rd, 32));
  }
}

// ----------------------------------------------------------------------------
// Independent C++ RV64IM Golden Reference Interpreter
// ----------------------------------------------------------------------------
struct RefMem {
  std::vector<uint8_t> bytes;
  RefMem() : bytes(RAM_SIZE, 0) {}

  void write_u32(uint64_t addr, uint32_t v) {
    size_t off = static_cast<size_t>(addr - RAM_BASE);
    if (off + 4 <= bytes.size()) std::memcpy(&bytes[off], &v, 4);
  }
  void write_u64(uint64_t addr, uint64_t v) {
    size_t off = static_cast<size_t>(addr - RAM_BASE);
    if (off + 8 <= bytes.size()) std::memcpy(&bytes[off], &v, 8);
  }
  uint32_t read_u32(uint64_t addr) const {
    uint32_t v = 0;
    size_t off = static_cast<size_t>(addr - RAM_BASE);
    if (off + 4 <= bytes.size()) std::memcpy(&v, &bytes[off], 4);
    return v;
  }
  uint64_t read_u64(uint64_t addr) const {
    uint64_t v = 0;
    size_t off = static_cast<size_t>(addr - RAM_BASE);
    if (off + 8 <= bytes.size()) std::memcpy(&v, &bytes[off], 8);
    return v;
  }
  void load_prog(uint64_t base, const std::vector<uint32_t>& prog) {
    for (size_t i = 0; i < prog.size(); ++i) write_u32(base + i * 4, prog[i]);
  }
};

struct RefHart {
  uint64_t pc = RAM_BASE;
  uint64_t x[32] = {};
  uint64_t hart_id = 0;
  bool     halted = false;
  uint64_t retired = 0;

  static int64_t sext(uint64_t val, int bits) {
    uint64_t mask = 1ULL << (bits - 1);
    return static_cast<int64_t>((val ^ mask) - mask);
  }

  void step(RefMem& mem) {
    if (halted) return;
    uint32_t insn = mem.read_u32(pc);
    uint32_t op   = insn & 0x7FU;
    uint32_t rd   = (insn >> 7) & 0x1FU;
    uint32_t f3   = (insn >> 12) & 0x7U;
    uint32_t rs1  = (insn >> 15) & 0x1FU;
    uint32_t rs2  = (insn >> 20) & 0x1FU;
    uint32_t f7   = (insn >> 25) & 0x7FU;

    uint64_t v1 = x[rs1];
    uint64_t v2 = x[rs2];
    int64_t imm_i = sext(insn >> 20, 12);
    int64_t imm_s = sext(((insn >> 25) << 5) | ((insn >> 7) & 0x1FU), 12);
    int64_t imm_b = sext((((insn >> 31) & 1U) << 12) | (((insn >> 7) & 1U) << 11) |
                         (((insn >> 25) & 0x3FU) << 5) | (((insn >> 8) & 0xFU) << 1), 13);
    int64_t imm_u = static_cast<int64_t>(static_cast<int32_t>(insn & 0xFFFFF000U));
    int64_t imm_j = sext((((insn >> 31) & 1U) << 20) | (((insn >> 12) & 0xFFU) << 12) |
                         (((insn >> 20) & 1U) << 11) | (((insn >> 21) & 0x3FFU) << 1), 21);

    uint64_t next_pc = pc + 4;
    uint64_t res = 0;
    bool we = false;

    switch (op) {
      case 0x37: res = static_cast<uint64_t>(imm_u); we = true; break;
      case 0x17: res = pc + static_cast<uint64_t>(imm_u); we = true; break;
      case 0x6F:
        if (insn == HALT()) { halted = true; next_pc = pc; }
        else { res = pc + 4; we = true; next_pc = pc + static_cast<uint64_t>(imm_j); }
        break;
      case 0x67: res = pc + 4; we = true; next_pc = (v1 + static_cast<uint64_t>(imm_i)) & ~1ULL; break;
      case 0x63: {
        bool tk = false;
        if (f3 == 0) tk = (v1 == v2);
        else if (f3 == 1) tk = (v1 != v2);
        else if (f3 == 4) tk = (static_cast<int64_t>(v1) < static_cast<int64_t>(v2));
        else if (f3 == 5) tk = (static_cast<int64_t>(v1) >= static_cast<int64_t>(v2));
        else if (f3 == 6) tk = (v1 < v2);
        else if (f3 == 7) tk = (v1 >= v2);
        if (tk) next_pc = pc + static_cast<uint64_t>(imm_b);
        break;
      }
      case 0x03: {
        uint64_t ea = v1 + static_cast<uint64_t>(imm_i);
        size_t off = static_cast<size_t>(ea - RAM_BASE);
        if (f3 == 0) res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int8_t>(mem.bytes[off])));
        else if (f3 == 1) { int16_t tmp; std::memcpy(&tmp, &mem.bytes[off], 2); res = static_cast<uint64_t>(static_cast<int64_t>(tmp)); }
        else if (f3 == 2) { int32_t tmp; std::memcpy(&tmp, &mem.bytes[off], 4); res = static_cast<uint64_t>(static_cast<int64_t>(tmp)); }
        else if (f3 == 3) { uint64_t tmp; std::memcpy(&tmp, &mem.bytes[off], 8); res = tmp; }
        else if (f3 == 4) res = static_cast<uint64_t>(mem.bytes[off]);
        else if (f3 == 5) { uint16_t tmp; std::memcpy(&tmp, &mem.bytes[off], 2); res = static_cast<uint64_t>(tmp); }
        else if (f3 == 6) { uint32_t tmp; std::memcpy(&tmp, &mem.bytes[off], 4); res = static_cast<uint64_t>(tmp); }
        we = true;
        break;
      }
      case 0x23: {
        uint64_t ea = v1 + static_cast<uint64_t>(imm_s);
        size_t off = static_cast<size_t>(ea - RAM_BASE);
        size_t nb = 1ULL << (f3 & 3U);
        std::memcpy(&mem.bytes[off], &v2, nb);
        break;
      }
      case 0x13: {
        uint32_t sh = (insn >> 20) & 0x3FU;
        if (f3 == 0) res = v1 + static_cast<uint64_t>(imm_i);
        else if (f3 == 2) res = (static_cast<int64_t>(v1) < imm_i) ? 1ULL : 0ULL;
        else if (f3 == 3) res = (v1 < static_cast<uint64_t>(imm_i)) ? 1ULL : 0ULL;
        else if (f3 == 4) res = v1 ^ static_cast<uint64_t>(imm_i);
        else if (f3 == 6) res = v1 | static_cast<uint64_t>(imm_i);
        else if (f3 == 7) res = v1 & static_cast<uint64_t>(imm_i);
        else if (f3 == 1) res = v1 << sh;
        else if (f3 == 5) res = ((insn >> 30) & 1U) ? static_cast<uint64_t>(static_cast<int64_t>(v1) >> sh) : (v1 >> sh);
        we = true;
        break;
      }
      case 0x33: {
        if (f7 == 1 && f3 == 0) res = v1 * v2;
        else if (f3 == 0) res = ((insn >> 30) & 1U) ? (v1 - v2) : (v1 + v2);
        else if (f3 == 1) res = v1 << (v2 & 0x3FU);
        else if (f3 == 2) res = (static_cast<int64_t>(v1) < static_cast<int64_t>(v2)) ? 1ULL : 0ULL;
        else if (f3 == 3) res = (v1 < v2) ? 1ULL : 0ULL;
        else if (f3 == 4) res = v1 ^ v2;
        else if (f3 == 5) res = ((insn >> 30) & 1U) ? static_cast<uint64_t>(static_cast<int64_t>(v1) >> (v2 & 0x3FU)) : (v1 >> (v2 & 0x3FU));
        else if (f3 == 6) res = v1 | v2;
        else if (f3 == 7) res = v1 & v2;
        we = true;
        break;
      }
      case 0x73:
        if (f3 != 0) {
          if (((insn >> 20) & 0xFFFU) == 0xF14U) res = hart_id;
          we = true;
        }
        break;
      case 0x0F: break;  // FENCE
      default:
        std::fprintf(stderr, "RefHart unknown opcode 0x%02x at PC=0x%" PRIx64 "\n", op, pc);
        std::exit(1);
    }
    if (we && rd != 0) x[rd] = res;
    x[0] = 0;
    pc = next_pc;
    retired++;
  }
};

// ----------------------------------------------------------------------------
// Live Verilator Dual-Pod Harness (`W2 Pod` & `W4 Pod`)
// ----------------------------------------------------------------------------
struct PodHarness {
  Vtb_pod_fusion_w2_w4_top* dut;
  RefMem ram;
  uint64_t cycles = 0;

  // 1-cycle pipelined IMEM & shared coherent DMEM response pipes
  bool     im0_rsp_v = false, im1_rsp_v = false, dm_rsp_v = false;
  uint64_t im0_rsp_d = 0,     im1_rsp_d = 0,     dm_rsp_d = 0;
  bool     last_dma_rsp = false;

  explicit PodHarness(Vtb_pod_fusion_w2_w4_top* d) : dut(d) {}

  void reset(uint8_t pod_sel, uint8_t core_en = 3, bool steer_en = true) {
    im0_rsp_v = im1_rsp_v = dm_rsp_v = false;
    im0_rsp_d = im1_rsp_d = dm_rsp_d = 0;
    cycles = 0;

    dut->clk_i                 = 0;
    dut->rst_i                 = 1;
    dut->pod_sel_i             = pod_sel;
    dut->core_en_i             = core_en;
    dut->fuse_req_i            = 0;
    dut->split_req_i           = 0;
    dut->sw_coop_ack_i         = 0;
    dut->pending_obligations_i = 0;
    dut->c0_asid_override_i    = 0x0042;
    dut->c1_asid_override_i    = 0x0042;
    dut->fault_or_irq_i        = 0;
    dut->pod_steer_en_i        = steer_en ? 1 : 0;
    dut->pod_dbg_reg_idx_i     = 0;

    dut->c0_imem_req_ready_i   = 1;
    dut->c0_imem_rsp_valid_i   = 0;
    dut->c0_imem_rsp_rdata_i   = 0;
    dut->c0_imem_rsp_fault_i   = 0;
    dut->c1_imem_req_ready_i   = 1;
    dut->c1_imem_rsp_valid_i   = 0;
    dut->c1_imem_rsp_rdata_i   = 0;
    dut->c1_imem_rsp_fault_i   = 0;

    dut->sh_dmem_req_ready_i   = 1;
    dut->sh_dmem_rsp_valid_i   = 0;
    dut->sh_dmem_rsp_rdata_i   = 0;
    dut->sh_dmem_rsp_fault_i   = 0;

    dut->ext_dma_req_valid_i   = 0;
    dut->ext_dma_req_addr_i    = 0;
    dut->ext_dma_req_wdata_i   = 0;
    dut->ext_dma_req_wstrb_i   = 0;

    for (int i = 0; i < 6; ++i) tick();
    dut->rst_i = 0;
    dut->eval();
    cycles = 0;
  }

  void tick() {
    // 1. Drive registered memory responses FIRST so rsp_ready_o updates, then req_ready_i (true II=1!)
    dut->c0_imem_rsp_valid_i = im0_rsp_v ? 1 : 0;
    dut->c0_imem_rsp_rdata_i = im0_rsp_d;
    dut->c1_imem_rsp_valid_i = im1_rsp_v ? 1 : 0;
    dut->c1_imem_rsp_rdata_i = im1_rsp_d;
    dut->sh_dmem_rsp_valid_i = dm_rsp_v  ? 1 : 0;
    dut->sh_dmem_rsp_rdata_i = dm_rsp_d;
    dut->eval();

    dut->c0_imem_req_ready_i = (!im0_rsp_v || dut->c0_imem_rsp_ready_o) ? 1 : 0;
    dut->c1_imem_req_ready_i = (!im1_rsp_v || dut->c1_imem_rsp_ready_o) ? 1 : 0;
    dut->sh_dmem_req_ready_i = (!dm_rsp_v  || dut->sh_dmem_rsp_ready_o) ? 1 : 0;
    dut->eval();

    // Sample handshakes strictly before rising clock edge
    bool im0_acc = !dut->rst_i && dut->c0_imem_req_valid_o && dut->c0_imem_req_ready_i;
    bool im1_acc = !dut->rst_i && dut->c1_imem_req_valid_o && dut->c1_imem_req_ready_i;
    bool dm_acc  = !dut->rst_i && dut->sh_dmem_req_valid_o && dut->sh_dmem_req_ready_i;
    bool im0_pop = im0_rsp_v && dut->c0_imem_rsp_ready_o;
    bool im1_pop = im1_rsp_v && dut->c1_imem_rsp_ready_o;
    bool dm_pop  = dm_rsp_v  && dut->sh_dmem_rsp_ready_o;
    last_dma_rsp = !dut->rst_i && (dut->ext_dma_rsp_valid_o != 0);

    uint64_t im0_addr = dut->c0_imem_req_addr_o;
    uint64_t im1_addr = dut->c1_imem_req_addr_o;
    uint64_t dm_addr  = dut->sh_dmem_req_addr_o;
    bool     dm_we    = dut->sh_dmem_req_we_o != 0;
    uint8_t  dm_ws    = dut->sh_dmem_req_wstrb_o;
    uint64_t dm_wd    = dut->sh_dmem_req_wdata_o;

    // Rising edge
    dut->clk_i = 1;
    dut->eval();
    // Falling edge
    dut->clk_i = 0;
    dut->eval();
    cycles++;

    // Update 1-cycle pipelined RAM responses
    if (dut->rst_i) {
      im0_rsp_v = im1_rsp_v = dm_rsp_v = false;
      return;
    }

    if (im0_acc) {
      im0_rsp_v = true;
      im0_rsp_d = ram.read_u64(im0_addr);
    } else if (im0_pop) {
      im0_rsp_v = false;
    }

    if (im1_acc) {
      im1_rsp_v = true;
      im1_rsp_d = ram.read_u64(im1_addr);
    } else if (im1_pop) {
      im1_rsp_v = false;
    }

    if (dm_acc) {
      uint64_t aligned = dm_addr & ~7ULL;
      size_t off = static_cast<size_t>(aligned - RAM_BASE);
      if (dm_we) {
        for (int b = 0; b < 8; ++b) {
          if ((dm_ws >> b) & 1U) {
            if (off + static_cast<size_t>(b) < ram.bytes.size()) {
              ram.bytes[off + static_cast<size_t>(b)] = static_cast<uint8_t>((dm_wd >> (8 * b)) & 0xFFU);
            }
          }
        }
        dm_rsp_d = 0;
      } else {
        dm_rsp_d = ram.read_u64(aligned);
      }
      dm_rsp_v = true;
    } else if (dm_pop) {
      dm_rsp_v = false;
    }
  }

  uint64_t read_gpr(int slice, uint32_t reg) {
    dut->pod_dbg_reg_idx_i = static_cast<uint8_t>(reg & 0x1FU);
    dut->eval();
    return (slice == 0) ? dut->o_pod_s0_dbg_reg_o : dut->o_pod_s1_dbg_reg_o;
  }

  std::array<uint64_t, 32> dump_gprs(int slice) {
    std::array<uint64_t, 32> out{};
    for (uint32_t r = 0; r < 32; ++r) out[r] = read_gpr(slice, r);
    return out;
  }

  bool request_fuse(int timeout = 128) {
    dut->sw_coop_ack_i = 1;
    dut->fuse_req_i    = 1;
    tick();
    dut->fuse_req_i = 0;
    for (int i = 0; i < timeout; ++i) {
      if (dut->o_fusion_active_o) {
        dut->sw_coop_ack_i = 0;
        return true;
      }
      tick();
    }
    dut->sw_coop_ack_i = 0;
    return false;
  }

  bool request_split(int timeout = 128) {
    dut->split_req_i = 1;
    tick();
    dut->split_req_i = 0;
    for (int i = 0; i < timeout; ++i) {
      if (dut->o_fusion_state_o == 0) return true;
      tick();
    }
    return false;
  }

  bool issue_dma_write(uint64_t addr, uint64_t wdata, uint8_t wstrb = 0xFF, int timeout = 64) {
    dut->ext_dma_req_valid_i = 1;
    dut->ext_dma_req_addr_i  = addr;
    dut->ext_dma_req_wdata_i = wdata;
    dut->ext_dma_req_wstrb_i = wstrb;
    bool accepted = false;
    for (int i = 0; i < timeout; ++i) {
      dut->eval();
      bool rdy = dut->ext_dma_req_ready_o != 0;
      tick();
      if (rdy) {
        accepted = true;
        dut->ext_dma_req_valid_i = 0;
        break;
      }
    }
    if (!accepted) {
      dut->ext_dma_req_valid_i = 0;
      return false;
    }
    for (int i = 0; i < timeout; ++i) {
      if (last_dma_rsp || dut->ext_dma_rsp_valid_o) return true;
      tick();
    }
    return false;
  }
};

void die(const std::string& msg) {
  std::cerr << "[FAIL] " << msg << "\n";
  std::exit(1);
}

void check(bool cond, const std::string& msg) {
  if (!cond) die(msg);
}

// ----------------------------------------------------------------------------
// Suite 1: Width Scaling & Cooperative Protocol Safety
// ----------------------------------------------------------------------------
void run_suite1_protocol(PodHarness& h, uint8_t pod_sel, const char* name, uint32_t base_w) {
  h.ram = RefMem{};
  // Warm Tile-L0 with a live cached load, then loop so cores stay alive without halting
  std::vector<uint32_t> loop;
  emit_li32(loop, 10, 0x80001800U);
  loop.push_back(LD(3, 10, 0));
  loop.push_back(ADDI(1, 1, 1));
  loop.push_back(ADDI(2, 2, 3));
  loop.push_back(JAL(0, -12));
  h.ram.load_prog(RAM_BASE, loop);
  h.ram.write_u64(0x80001800U, 0x1122334455667788ULL);
  h.reset(pod_sel, 3, true);

  // Wait long enough for Slice 0 & 1 to warm Tile-L0 with the live load
  for (int i = 0; i < 160; ++i) h.tick();
  check(h.dut->o_fusion_state_o == 0, std::string(name) + " S1: not in FS_INDEPENDENT");
  check(h.dut->o_fusion_effective_width_o == base_w, std::string(name) + " S1: Split width mismatch");
  check(h.dut->o_pod_l0_mode_fused_o == 0, std::string(name) + " S1: L0 should be Split");

  // 1a. Reject without sw_coop_ack_i
  h.dut->sw_coop_ack_i = 0;
  h.dut->fuse_req_i    = 1;
  bool saw_rej = false;
  for (int i = 0; i < 3; ++i) {
    h.tick();
    if (h.dut->o_fusion_protocol_reject_o) saw_rej = true;
  }
  h.dut->fuse_req_i = 0;
  h.tick();
  check(saw_rej && h.dut->o_fusion_state_o == 0, std::string(name) + " S1: missing sw_coop_ack not rejected");

  // 1b. Reject on ASID mismatch
  h.dut->c0_asid_override_i = 0x0011;
  h.dut->c1_asid_override_i = 0x0022;
  h.dut->sw_coop_ack_i      = 1;
  h.dut->fuse_req_i         = 1;
  saw_rej = false;
  for (int i = 0; i < 3; ++i) {
    h.tick();
    if (h.dut->o_fusion_protocol_reject_o) saw_rej = true;
  }
  h.dut->fuse_req_i    = 0;
  h.dut->sw_coop_ack_i = 0;
  h.dut->c0_asid_override_i = 0x0042;
  h.dut->c1_asid_override_i = 0x0042;
  h.tick();
  check(saw_rej && h.dut->o_fusion_state_o == 0, std::string(name) + " S1: ASID mismatch not rejected");

  // 1c. Legal FUSE with pending_obligations drain -> verify 2*BASE_WIDTH + L0 Flash-Inv
  h.dut->pending_obligations_i = 3;
  h.dut->sw_coop_ack_i         = 1;
  h.dut->fuse_req_i            = 1;
  h.tick();
  h.dut->fuse_req_i            = 0;
  for (int i = 0; i < 2; ++i) h.tick();
  h.dut->pending_obligations_i = 0;
  bool entered = false;
  for (int i = 0; i < 64; ++i) {
    if (h.dut->o_fusion_active_o) { entered = true; break; }
    h.tick();
  }
  h.dut->sw_coop_ack_i = 0;
  check(entered, std::string(name) + " S1: failed to enter FS_FUSED_RUN");
  check(h.dut->o_fusion_effective_width_o == 2 * base_w, std::string(name) + " S1: Fused width mismatch");
  check(h.dut->o_pod_l0_mode_fused_o == 1, std::string(name) + " S1: Tile-L0 did not switch to Fused mode");
  check(h.dut->o_pod_l0_flash_inv_cnt_o >= 1, std::string(name) + " S1: Missing Flash-Inv on FUSE");

  // Warm Fused Tile-L0 before splitting back so SPLIT Flash-Inv clears live lines too!
  for (int i = 0; i < 120; ++i) h.tick();

  // 1d. Clean SPLIT back to FS_INDEPENDENT
  check(h.request_split(), std::string(name) + " S1: failed to SPLIT back");
  check(h.dut->o_fusion_effective_width_o == base_w, std::string(name) + " S1: Post-split width mismatch");
  check(h.dut->o_pod_l0_mode_fused_o == 0, std::string(name) + " S1: Tile-L0 did not return to Split");
  check(h.dut->o_pod_l0_flash_inv_cnt_o >= 2, std::string(name) + " S1: Missing Flash-Inv on SPLIT");

  std::printf("  [PASS] %s Suite 1 (Protocol & Width %u <-> %u, Flash-Inv=%u)\n",
              name, base_w, 2 * base_w, h.dut->o_pod_l0_flash_inv_cnt_o);
}

// ----------------------------------------------------------------------------
// Suite 2: Split-Mode Dual-Hart Execution + Live 16-Round SWMR Coherence
//          Ping-Pong + External Coherent DMA Write
// ----------------------------------------------------------------------------
void run_suite2_swmr_coherence(PodHarness& h, uint8_t pod_sel, const char* name) {
  h.ram = RefMem{};
  constexpr uint32_t DATA_BASE  = 0x80002000U;  // Mailbox @ +0, Payload @ +8, DMA @ +64
  constexpr int      ROUNDS     = 16;

  // Unified boot dispatch at 0x80000000 via CSRRS mhartid
  std::vector<uint32_t> boot;
  boot.push_back(CSRR_MHARTID(5));       // t0 = mhartid
  boot.push_back(BNE(5, 0, 0x400 - 4));  // Hart 1 -> 0x80000400

  // Hart 0 (Slice 0): 16-round SWMR ping-pong producer + post-ping-pong DMA observer
  // x10 = DATA_BASE, x11 = expected turn (0, 2, 4, ..., 30), x12 = target (32), x13 = sum
  emit_li32(boot, 10, DATA_BASE);
  boot.push_back(ADDI(11, 0, 0));
  boot.push_back(ADDI(12, 0, ROUNDS * 2));
  boot.push_back(ADDI(13, 0, 0));

  size_t h0_wait = boot.size();
  boot.push_back(LD(6, 10, 0));           // t1 = mailbox (cacheable Tile-L0!)
  boot.push_back(BNE(6, 11, -4));         // spin until mailbox == turn (must snoop-inv!)
  boot.push_back(LD(7, 10, 8));           // t2 = payload
  boot.push_back(ADD(13, 13, 7));         // sum += payload
  boot.push_back(ADDI(7, 7, 17));         // payload' = payload + 17
  boot.push_back(SD(7, 10, 8));           // write payload (invalidates Slice 1 Bank 1!)
  boot.push_back(ADDI(6, 6, 1));          // turn + 1
  boot.push_back(SD(6, 10, 0));           // release mailbox to Hart 1!
  boot.push_back(ADDI(11, 11, 2));        // next expected turn += 2
  boot.push_back(BLT(11, 12, static_cast<int32_t>((h0_wait - boot.size()) * 4)));

  // Wait for final turn == 32 from Hart 1, then spin on DMA line @ +64 until non-zero!
  boot.push_back(LD(6, 10, 0));
  boot.push_back(BNE(6, 12, -4));
  boot.push_back(LD(14, 10, 8));          // final payload
  boot.push_back(SD(13, 10, 16));         // store Hart 0 sum @ +16
  // Warm DMA line in Bank 0 & wait for external DMA write @ +64 (expected 0x5A5A)
  boot.push_back(LD(15, 10, 64));
  boot.push_back(BEQ(15, 0, -4));
  boot.push_back(HALT());

  // Hart 1 (Slice 1) @ 0x80000400: 16-round SWMR responder + DMA observer
  std::vector<uint32_t> h1;
  emit_li32(h1, 10, DATA_BASE);
  h1.push_back(ADDI(11, 0, 1));           // expected turn = 1, 3, ..., 31
  h1.push_back(ADDI(12, 0, ROUNDS * 2));
  h1.push_back(ADDI(13, 0, 0));           // Hart 1 sum

  size_t h1_wait = h1.size();
  h1.push_back(LD(6, 10, 0));             // spin on cached mailbox (Bank 1)
  h1.push_back(BNE(6, 11, -4));
  h1.push_back(LD(7, 10, 8));             // load fresh payload written by Hart 0
  h1.push_back(ADD(13, 13, 7));
  h1.push_back(ADDI(7, 7, 29));           // payload' = payload + 29
  h1.push_back(SD(7, 10, 8));             // store payload (invalidates Slice 0 Bank 0!)
  h1.push_back(ADDI(6, 6, 1));
  h1.push_back(SD(6, 10, 0));             // release mailbox to Hart 0!
  h1.push_back(ADDI(11, 11, 2));
  h1.push_back(BLT(11, 12, static_cast<int32_t>((h1_wait - h1.size()) * 4)));
  h1.push_back(SD(13, 10, 24));           // store Hart 1 sum @ +24
  // Warm DMA line in Bank 1 & spin until external coherent DMA writes it!
  h1.push_back(LD(15, 10, 64));
  h1.push_back(BEQ(15, 0, -4));
  h1.push_back(HALT());

  h.ram.load_prog(RAM_BASE, boot);
  h.ram.load_prog(RAM_BASE + 0x400, h1);
  h.ram.write_u64(DATA_BASE + 0, 0);
  h.ram.write_u64(DATA_BASE + 8, 100);    // initial payload = 100
  h.ram.write_u64(DATA_BASE + 64, 0);     // initial DMA slot = 0

  h.reset(pod_sel, 3, true);

  bool dma_sent = false;
  constexpr uint64_t DMA_MAGIC = 0xCAFEBABE12345A5AULL;
  for (int cyc = 0; cyc < 15000; ++cyc) {
    h.tick();
    // Wait until both harts finished the 16 ping-pong rounds (mailbox == 32)
    // and warmed their Tile-L0 banks with DMA line == 0, then fire coherent DMA!
    if (!dma_sent && h.ram.read_u64(DATA_BASE + 0) == static_cast<uint64_t>(ROUNDS * 2) &&
        h.ram.read_u64(DATA_BASE + 16) != 0 && h.ram.read_u64(DATA_BASE + 24) != 0) {
      for (int w = 0; w < 24; ++w) h.tick();  // let both harts warm DMA line in Tile-L0
      check(h.issue_dma_write(DATA_BASE + 64, DMA_MAGIC, 0xFF),
            std::string(name) + " S2: external coherent DMA write timed out");
      dma_sent = true;
    }
    if (h.dut->o_pod_s0_halted_o && h.dut->o_pod_s1_halted_o) break;
  }

  check(h.dut->o_pod_s0_halted_o && h.dut->o_pod_s1_halted_o,
        std::string(name) + " S2: Split SWMR ping-pong or DMA spin deadlocked!");

  // Golden analytic check
  uint64_t exp_pay = 100, exp_s0 = 0, exp_s1 = 0;
  for (int r = 0; r < ROUNDS; ++r) {
    exp_s0 += exp_pay;
    exp_pay += 17;
    exp_s1 += exp_pay;
    exp_pay += 29;
  }
  uint64_t got_s0  = h.read_gpr(0, 13);
  uint64_t got_s1  = h.read_gpr(1, 13);
  uint64_t got_pay = h.read_gpr(0, 14);
  uint64_t dma_s0  = h.read_gpr(0, 15);
  uint64_t dma_s1  = h.read_gpr(1, 15);

  check(got_s0 == exp_s0, std::string(name) + " S2: Hart 0 sum mismatch (stale read!)");
  check(got_s1 == exp_s1, std::string(name) + " S2: Hart 1 sum mismatch (stale read!)");
  check(got_pay == exp_pay, std::string(name) + " S2: final payload mismatch");
  check(dma_s0 == DMA_MAGIC && dma_s1 == DMA_MAGIC,
        std::string(name) + " S2: external coherent DMA write missed Tile-L0 snoop!");
  check(h.dut->o_pod_l0_snoop_inv_cnt_o >= 32,
        std::string(name) + " S2: expected >= 32 SWMR Tile-L0 snoop invalidations");
  check(h.dut->o_coh_dir_req_ctr_o > 0 && h.dut->o_coh_snoop_ctr_o > 0,
        std::string(name) + " S2: u_coh_xbar counters did not advance");

  std::printf("  [PASS] %s Suite 2 (Split SWMR 16-rnd + Ext DMA: snoop_inv=%u, dir_req=%u, xbar_snoop=%u, cyc=%" PRIu64 ")\n",
              name, h.dut->o_pod_l0_snoop_inv_cnt_o, h.dut->o_coh_dir_req_ctr_o,
              h.dut->o_coh_snoop_ctr_o, h.cycles);
}

// ----------------------------------------------------------------------------
// Suite 3: Dynamic SPLIT -> FUSE -> SPLIT -> FUSE + Fault/IRQ Recovery
//          with 100% Bit-Exact PC & x0..x31 Preservation on BOTH Slices!
// ----------------------------------------------------------------------------
void run_suite3_dynamic_transitions(PodHarness& h, uint8_t pod_sel, const char* name) {
  h.ram = RefMem{};
  constexpr uint32_t H0_DATA = 0x80003000U;
  constexpr uint32_t H1_DATA = 0x80003200U;

  // Unified boot dispatch
  std::vector<uint32_t> h0;
  h0.push_back(CSRR_MHARTID(5));
  h0.push_back(BNE(5, 0, 0x400 - 4));  // Hart 1 -> 0x80000400

  // Hart 0: stateful multi-register loop + memory read/write (60 iterations)
  emit_li32(h0, 10, H0_DATA);
  h0.push_back(ADDI(11, 0, 60));   // loop counter
  h0.push_back(ADDI(12, 0, 7));    // acc0
  h0.push_back(ADDI(13, 0, 19));   // acc1
  h0.push_back(ADDI(14, 0, 31));   // acc2
  h0.push_back(ADDI(15, 0, 53));   // acc3
  h0.push_back(SD(12, 10, 0));     // seed even line (pa[6]==0)
  h0.push_back(SD(13, 10, 64));    // seed odd line  (pa[6]==1)

  size_t h0_loop = h0.size();
  h0.push_back(LD(16, 10, 0));     // even bank
  h0.push_back(LD(17, 10, 64));    // odd bank
  h0.push_back(ADD(12, 12, 16));
  h0.push_back(XOR(13, 13, 17));
  h0.push_back(ADDI(14, 14, 11));
  h0.push_back(ADD(15, 15, 14));
  h0.push_back(ADDI(12, 12, 5));
  h0.push_back(ADDI(13, 13, 9));
  h0.push_back(SD(12, 10, 0));
  h0.push_back(SD(13, 10, 64));
  h0.push_back(ADDI(11, 11, -1));
  h0.push_back(BNE(11, 0, static_cast<int32_t>((h0_loop - h0.size()) * 4)));
  h0.push_back(XOR(18, 12, 13));
  h0.push_back(ADD(18, 18, 15));
  h0.push_back(SD(18, 10, 128));
  h0.push_back(HALT());

  // Hart 1 @ 0x80000400: completely independent stateful workload (50 iterations)
  std::vector<uint32_t> h1;
  emit_li32(h1, 20, H1_DATA);
  h1.push_back(ADDI(21, 0, 50));
  h1.push_back(ADDI(22, 0, 101));
  h1.push_back(ADDI(23, 0, 211));
  h1.push_back(ADDI(24, 0, 307));
  h1.push_back(SD(22, 20, 0));

  size_t h1_loop = h1.size();
  h1.push_back(LD(25, 20, 0));
  h1.push_back(ADD(22, 22, 25));
  h1.push_back(ADDI(22, 22, 3));
  h1.push_back(XOR(23, 23, 22));
  h1.push_back(ADD(24, 24, 23));
  h1.push_back(SD(22, 20, 0));
  h1.push_back(ADDI(21, 21, -1));
  h1.push_back(BNE(21, 0, static_cast<int32_t>((h1_loop - h1.size()) * 4)));
  h1.push_back(SD(24, 20, 8));
  h1.push_back(HALT());

  // Build golden reference oracle for Hart 0 and Hart 1 independently
  RefMem ref_mem;
  ref_mem.load_prog(RAM_BASE, h0);
  ref_mem.load_prog(RAM_BASE + 0x400, h1);
  RefHart ref0{RAM_BASE, {}, 0, false, 0};
  RefHart ref1{RAM_BASE, {}, 1, false, 0};
  for (int i = 0; i < 10000 && (!ref0.halted || !ref1.halted); ++i) {
    ref0.step(ref_mem);
    ref1.step(ref_mem);
  }
  check(ref0.halted && ref1.halted, "RefHart S3 did not halt");

  // Run live hardware with mid-program SPLIT -> FUSE -> SPLIT -> FUSE -> FAULT_IRQ -> SPLIT!
  h.ram = RefMem{};
  h.ram.load_prog(RAM_BASE, h0);
  h.ram.load_prog(RAM_BASE + 0x400, h1);
  h.reset(pod_sel, 3, true);

  // Phase A: Split run (45 cycles)
  for (int i = 0; i < 45; ++i) h.tick();
  check(h.dut->o_fusion_state_o == 0, std::string(name) + " S3: Phase A not Split");

  // Phase B: Dynamic FUSE #1 mid-program! Snapshot Hart 1 PC & x0..x31 upon entering FUSE
  check(h.request_fuse(), std::string(name) + " S3: FUSE #1 failed");
  uint64_t h1_frozen_pc = h.dut->o_c1_arch_pc_o;
  auto h1_frozen_regs   = h.dump_gprs(1);
  check(h.dut->o_fusion_h1_saved_pc_o == h1_frozen_pc,
        std::string(name) + " S3: h1_saved_pc mismatch on FUSE #1");

  // Run 55 cycles in Fused mode (Slice 0 runs at 2*BASE_WIDTH while Slice 1 is frozen!)
  for (int i = 0; i < 55; ++i) {
    h.tick();
    check(h.dut->o_c1_arch_pc_o == h1_frozen_pc, std::string(name) + " S3: Hart 1 PC drifted while FUSED!");
  }

  // Phase C: Dynamic SPLIT #1 mid-program! Verify exact Hart 1 PC & GPR restoration!
  check(h.request_split(), std::string(name) + " S3: SPLIT #1 failed");
  check(h.dut->o_c1_arch_pc_o == h1_frozen_pc, std::string(name) + " S3: Hart 1 PC lost across SPLIT #1");
  auto h1_after_split = h.dump_gprs(1);
  for (int r = 0; r < 32; ++r) {
    check(h1_after_split[r] == h1_frozen_regs[r],
          std::string(name) + " S3: Hart 1 x" + std::to_string(r) + " corrupted across SPLIT #1");
  }

  // Run 30 cycles in Split mode (both harts advance!)
  for (int i = 0; i < 30; ++i) h.tick();

  // Phase D: Re-FUSE #2, run 35 cycles, then inject ASYNC `fault_or_irq_i`!
  check(h.request_fuse(), std::string(name) + " S3: FUSE #2 failed");
  uint64_t h1_frozen_pc2 = h.dut->o_c1_arch_pc_o;
  for (int i = 0; i < 35; ++i) h.tick();
  h.dut->fault_or_irq_i = 1;
  h.tick();
  h.dut->fault_or_irq_i = 0;
  bool recovered = false;
  for (int i = 0; i < 128; ++i) {
    if (h.dut->o_fusion_state_o == 0) { recovered = true; break; }
    h.tick();
  }
  check(recovered, std::string(name) + " S3: fault_or_irq_i failed to trigger recovery SPLIT");
  check(h.dut->o_c1_arch_pc_o == h1_frozen_pc2, std::string(name) + " S3: Hart 1 PC lost across IRQ split");

  // Run to completion in Split mode!
  for (int i = 0; i < 12000 && !(h.dut->o_pod_s0_halted_o && h.dut->o_pod_s1_halted_o); ++i) {
    h.tick();
  }
  check(h.dut->o_pod_s0_halted_o && h.dut->o_pod_s1_halted_o,
        std::string(name) + " S3: Harts did not finish after dynamic transitions");
  // Drain any final buffered stores from both slices cleanly
  for (int i = 0; i < 64; ++i) h.tick();

  // Bit-exact x0..x31, PC, and RAM comparison against RefHart!
  auto got0 = h.dump_gprs(0);
  auto got1 = h.dump_gprs(1);
  for (int r = 0; r < 32; ++r) {
    check(got0[r] == ref0.x[r], std::string(name) + " S3: Hart 0 x" + std::to_string(r) + " mismatch");
    check(got1[r] == ref1.x[r], std::string(name) + " S3: Hart 1 x" + std::to_string(r) + " mismatch");
  }
  check(h.dut->o_c0_arch_pc_o == ref0.pc && h.dut->o_c1_arch_pc_o == ref1.pc,
        std::string(name) + " S3: Final PC mismatch");
  check(h.ram.read_u64(H0_DATA + 128) == ref_mem.read_u64(H0_DATA + 128),
        std::string(name) + " S3: Hart 0 RAM checksum mismatch");
  check(h.ram.read_u64(H1_DATA + 8) == ref_mem.read_u64(H1_DATA + 8),
        std::string(name) + " S3: Hart 1 RAM checksum mismatch");
  check(h.dut->o_pod_l0_flash_inv_cnt_o >= 4,
        std::string(name) + " S3: Expected >= 4 Flash-Inv barriers across 2x(FUSE+SPLIT)");

  std::printf("  [PASS] %s Suite 3 (SPLIT->FUSE->SPLIT->FUSE->IRQ->SPLIT bit-exact x0..x31 & RAM, flash_inv=%u, cyc=%" PRIu64 ")\n",
              name, h.dut->o_pod_l0_flash_inv_cnt_o, h.cycles);
}

// ----------------------------------------------------------------------------
// Suite 4: Joint Cross-Slice LSQ Bridge (`pod_lsq_bridge`) Disambiguation,
//          Multi-Store Forwarding & Partial-Overlap Stall Stress
// ----------------------------------------------------------------------------
void run_suite4_lsq_bridge(PodHarness& h, uint8_t pod_sel, const char* name) {
  constexpr uint32_t LSQ_BASE = 0x80003800U;
  std::vector<uint32_t> prog;
  emit_li32(prog, 10, LSQ_BASE);
  // Build 64-bit pattern x11 = 0x11223344_AABBCCDD
  emit_li32(prog, 11, 0x11223344U);
  prog.push_back(SLLI(11, 11, 32));
  emit_li32(prog, 12, 0xAABBCCDDU);
  prog.push_back(SLLI(12, 12, 32));
  prog.push_back(SRLI(12, 12, 32));
  prog.push_back(OR(11, 11, 12));

  // Case 4A: Immediate intra-bundle / back-to-back SD -> LD / LW / LWU / LH / LHU / LB / LBU
  prog.push_back(SD(11, 10, 0));     // Store 8B into pod_lsq_bridge
  prog.push_back(LD(13, 10, 0));     // Full 64-bit cross-slice forward
  prog.push_back(LW(14, 10, 0));     // Signed low word (0xFFFFFFFF_AABBCCDD)
  prog.push_back(LWU(15, 10, 4));    // Unsigned high word (0x00000000_11223344)
  prog.push_back(LH(16, 10, 2));     // Signed half @ +2 (0xFFFFFFFF_FFFFAABB)
  prog.push_back(LHU(17, 10, 6));    // Unsigned half @ +6 (0x00000000_00001122)
  prog.push_back(LB(18, 10, 1));     // Signed byte @ +1 (0xFFFFFFFF_FFFFFFCC)
  prog.push_back(LBU(19, 10, 5));    // Unsigned byte @ +5 (0x00000000_00000033)

  // Case 4B: Multi-store coalesced forwarding (SW @ +0 + SW @ +4 -> LD @ +0)
  emit_li32(prog, 20, 0xDEADBEEFU);
  emit_li32(prog, 21, 0x0BADF00DU);
  prog.push_back(SW(20, 10, 16));    // low 4 bytes
  prog.push_back(SW(21, 10, 20));    // high 4 bytes
  prog.push_back(LD(22, 10, 16));    // MUST merge BOTH stores -> 0x0BADF00D_DEADBEEF!

  // Case 4C: Partial-overlap ordering hazard!
  // Seed RAM[+32] = x11, FENCE to drain to RAM, then overwrite ONLY byte +33 with 0x7E
  // and IMMEDIATELY execute LD @ +32 -> MUST detect partial overlap, stall/drain, and
  // return 0x11223344_AABB7EDD (ZERO stale byte 1, ZERO clobbered bytes 0,2..7)!
  prog.push_back(SD(11, 10, 32));
  prog.push_back(FENCE());
  prog.push_back(ADDI(23, 0, 0x7E));
  prog.push_back(SB(23, 10, 33));    // 1-byte store into pod_lsq_bridge
  prog.push_back(LD(24, 10, 32));    // partial-overlap 8-byte load -> MUST STALL & DRAIN!

  // Repeat partial-overlap on odd cache line (pa[6]==1) with SH @ +68 -> LD @ +64
  prog.push_back(SD(11, 10, 64));
  prog.push_back(FENCE());
  emit_li32(prog, 25, 0x55AAU);
  prog.push_back(SH(25, 10, 68));
  prog.push_back(LD(26, 10, 64));    // -> 0x112255AA_AABBCCDD!

  // Case 4D: Store-after-store overwrite (older SD then younger SB on same byte -> youngest wins!)
  prog.push_back(SD(11, 10, 80));
  prog.push_back(ADDI(27, 0, 0x42));
  prog.push_back(SB(27, 10, 80));
  prog.push_back(LD(28, 10, 80));    // full coverage (SD+SB in SQ) -> 0x11223344_AABBCC42!

  prog.push_back(SD(22, 10, 128));
  prog.push_back(SD(24, 10, 136));
  prog.push_back(SD(26, 10, 144));
  prog.push_back(SD(28, 10, 152));
  prog.push_back(HALT());

  // Golden oracle
  RefMem ref_mem;
  ref_mem.load_prog(RAM_BASE, prog);
  RefHart ref{RAM_BASE, {}, 0, false, 0};
  for (int i = 0; i < 1000 && !ref.halted; ++i) ref.step(ref_mem);
  check(ref.halted, "RefHart S4 did not halt");

  // Run in FS_FUSED_RUN (enable core 0 & 1, fuse right away at start!)
  h.ram = RefMem{};
  h.ram.load_prog(RAM_BASE, prog);
  h.reset(pod_sel, 3, true);
  check(h.request_fuse(), std::string(name) + " S4: failed to enter FUSED mode");

  for (int i = 0; i < 4000 && !h.dut->o_pod_s0_halted_o; ++i) h.tick();
  check(h.dut->o_pod_s0_halted_o, std::string(name) + " S4: LSQ stress did not halt");
  for (int i = 0; i < 32; ++i) h.tick();

  auto got = h.dump_gprs(0);
  for (int r = 0; r < 32; ++r) {
    if (got[r] != ref.x[r]) {
      std::fprintf(stderr, "%s S4 reg x%d mismatch: got=0x%" PRIx64 " exp=0x%" PRIx64 "\n",
                   name, r, got[r], ref.x[r]);
      std::exit(1);
    }
  }
  for (uint32_t off = 128; off <= 152; off += 8) {
    check(h.ram.read_u64(LSQ_BASE + off) == ref_mem.read_u64(LSQ_BASE + off),
          std::string(name) + " S4: RAM mismatch at +" + std::to_string(off));
  }
  check(h.dut->o_pod_lsq_fwd_cnt_o >= 6,
        std::string(name) + " S4: expected >= 6 pod_lsq_bridge forwards");
  check(h.dut->o_pod_lsq_stall_cnt_o >= 2,
        std::string(name) + " S4: expected >= 2 partial-overlap LSQ stalls");

  std::printf("  [PASS] %s Suite 4 (Joint Cross-Slice LSQ Bridge: lsq_fwd=%u, lsq_stall=%u, bit-exact!)\n",
              name, h.dut->o_pod_lsq_fwd_cnt_o, h.dut->o_pod_lsq_stall_cnt_o);
}

// ----------------------------------------------------------------------------
// Suite 5: Live Fused-Mode Speedup Benchmark + Co-Steering Ablation +
//          Concurrent Dual-Bank `pa[6]` Tile-L0 Hit Verification
// ----------------------------------------------------------------------------
struct BenchResult {
  uint64_t cycles = 0;
  uint32_t retired = 0;
  uint32_t co_steered = 0;
  uint32_t local_bypass = 0;
  uint32_t remote_stalls = 0;
  uint32_t lsq_fwds = 0;
  uint32_t l0_s0_hits = 0;
  uint32_t l0_s1_hits = 0;
  uint32_t l0_dual_hits = 0;
  std::array<uint64_t, 32> regs{};
  uint64_t ram_checksum = 0;
};

std::vector<uint32_t> build_speedup_kernel(uint32_t data_base, int iters) {
  std::vector<uint32_t> p;
  // Registers:
  //   x8  = data_base (even cache line: pa[6] == 0 -> Bank 0)
  //   x9  = scratch base (data_base + 128)
  //   x10 = loop counter = iters
  //   x11..x14 = 4 dependent ALU accumulator chains (4-way ILP, intra-chain RAW!)
  //   x15..x18 = 4 auxiliary state registers
  //   x20, x21 = dual even/odd pa[6] Tile-L0 load destinations
  //   x22      = LSQ store-to-load forwarded value
  emit_li32(p, 8, data_base);
  p.push_back(ADDI(9, 8, 128));
  p.push_back(ADDI(10, 0, iters));
  p.push_back(ADDI(11, 0, 13));
  p.push_back(ADDI(12, 0, 29));
  p.push_back(ADDI(13, 0, 47));
  p.push_back(ADDI(14, 0, 71));
  p.push_back(ADDI(15, 0, 3));
  p.push_back(ADDI(16, 0, 5));
  p.push_back(ADDI(17, 0, 7));
  p.push_back(ADDI(18, 0, 11));

  size_t loop_pc = p.size();

  // Stage 1: Dual concurrent even/odd `pa[6]` Tile-L0 streaming loads + 2 ALU ops
  //   LD x20, 0(x8)  -> pa[6]==0 (Bank 0)
  //   LD x21, 64(x8) -> pa[6]==1 (Bank 1)  ==> concurrent dual-bank hit in Fused mode!
  p.push_back(LD(20, 8, 0));
  p.push_back(LD(21, 8, 64));
  p.push_back(ADDI(15, 15, 1));
  p.push_back(ADDI(16, 16, 3));

  // Stage 2A: 4 interleaved dependent ALU chains (5 rounds = 20 ops -> saturates W4 Pod 4-wide!)
  //   Each chain has 1-cycle RAW producer->consumer locality:
  //     * With `pod_steer_c` (`pod_steer_en_i=1`): co-steered to producer's slice (0-cyc bypass!)
  //     * With naive RR (`pod_steer_en_i=0`): bounces across slices (1-cyc remote ring stall!)
  p.push_back(ADD(11, 11, 20));
  p.push_back(ADD(12, 12, 21));
  p.push_back(ADD(13, 13, 15));
  p.push_back(ADD(14, 14, 16));

  p.push_back(XOR(11, 11, 17));
  p.push_back(XOR(12, 12, 18));
  p.push_back(ADDI(13, 13, 19));
  p.push_back(ADDI(14, 14, 23));

  p.push_back(ADDI(11, 11, 7));
  p.push_back(ADDI(12, 12, 11));
  p.push_back(XOR(13, 13, 15));
  p.push_back(XOR(14, 14, 16));

  p.push_back(ADD(11, 11, 17));
  p.push_back(ADD(12, 12, 18));
  p.push_back(ADDI(13, 13, 31));
  p.push_back(ADDI(14, 14, 37));

  p.push_back(XOR(11, 11, 15));
  p.push_back(XOR(12, 12, 16));
  p.push_back(ADD(13, 13, 17));
  p.push_back(ADD(14, 14, 18));

  // Stage 2B: 2-way tightly dependent ALU pairs (back-to-back 1-cycle RAW -> exposes
  //           naive RR ring bounces on W2 Pod 2-wide as well as W4 Pod!)
  p.push_back(ADDI(11, 11, 13));
  p.push_back(ADDI(12, 12, 17));
  p.push_back(XOR(11, 11, 15));
  p.push_back(XOR(12, 12, 16));
  p.push_back(ADD(11, 11, 17));
  p.push_back(ADD(12, 12, 18));
  p.push_back(ADDI(13, 13, 29));
  p.push_back(ADDI(14, 14, 31));
  p.push_back(XOR(13, 13, 17));
  p.push_back(XOR(14, 14, 18));
  p.push_back(ADD(13, 13, 15));
  p.push_back(ADD(14, 14, 16));

  // Stage 3: Cross-slice LSQ store-to-load forwarding + independent updates
  p.push_back(SD(11, 9, 0));       // Store x11 into pod_lsq_bridge
  p.push_back(ADDI(17, 17, 5));
  p.push_back(ADDI(18, 18, 9));
  p.push_back(LD(22, 9, 0));       // Forwarded directly from pod_lsq_bridge!

  // Fold forwarded value & decrement loop counter
  p.push_back(XOR(14, 14, 22));
  p.push_back(ADDI(10, 10, -1));
  p.push_back(BNE(10, 0, static_cast<int32_t>((loop_pc - p.size()) * 4)));

  // Epilogue checksum
  p.push_back(XOR(28, 11, 12));
  p.push_back(XOR(29, 13, 14));
  p.push_back(ADD(30, 28, 29));
  p.push_back(SD(30, 9, 16));
  p.push_back(HALT());
  return p;
}

BenchResult run_bench_cfg(PodHarness& h, uint8_t pod_sel, const std::vector<uint32_t>& prog,
                          uint32_t data_base, bool fused, bool steer_en) {
  h.ram = RefMem{};
  h.ram.load_prog(RAM_BASE, prog);
  // Seed Bank 0 (even line @ +0) & Bank 1 (odd line @ +64)
  h.ram.write_u64(data_base + 0,  0x0123456789ABCDEFULL);
  h.ram.write_u64(data_base + 64, 0x0F1E2D3C4B5A6978ULL);

  h.reset(pod_sel, fused ? 3 : 1, steer_en);
  if (fused) {
    check(h.request_fuse(), "Bench: failed to enter FS_FUSED_RUN");
  }
  uint64_t start_cyc = h.cycles;
  for (int i = 0; i < 20000 && !h.dut->o_pod_s0_halted_o; ++i) {
    h.tick();
  }
  check(h.dut->o_pod_s0_halted_o, "Bench: kernel did not halt within 20000 cycles");
  uint64_t exec_cyc = h.cycles - start_cyc;
  // Drain final stores cleanly
  for (int i = 0; i < 32; ++i) h.tick();

  BenchResult r;
  r.cycles        = exec_cyc;
  r.retired       = h.dut->o_c0_commit_ctr_o;
  r.co_steered    = h.dut->o_pod_co_steered_cnt_o;
  r.local_bypass  = h.dut->o_pod_local_bypass_cnt_o;
  r.remote_stalls = h.dut->o_pod_remote_stall_cnt_o;
  r.lsq_fwds      = h.dut->o_pod_lsq_fwd_cnt_o;
  r.l0_s0_hits    = h.dut->o_pod_l0_s0_hit_cnt_o;
  r.l0_s1_hits    = h.dut->o_pod_l0_s1_hit_cnt_o;
  r.l0_dual_hits  = h.dut->o_pod_l0_dual_bank_hit_cnt_o;
  r.regs          = h.dump_gprs(0);
  r.ram_checksum  = h.ram.read_u64(data_base + 128 + 16);
  return r;
}

struct PodBenchSummary {
  const char* name;
  uint32_t    base_w;
  BenchResult single;
  BenchResult fused_rr;
  BenchResult fused_co;
};

PodBenchSummary run_suite5_speedup(PodHarness& h, uint8_t pod_sel, const char* name,
                                   uint32_t base_w, double min_speedup) {
  constexpr uint32_t DATA_BASE = 0x80004000U;
  constexpr int      ITERS     = 40;
  auto prog = build_speedup_kernel(DATA_BASE, ITERS);

  // Golden reference oracle
  RefMem ref_mem;
  ref_mem.load_prog(RAM_BASE, prog);
  ref_mem.write_u64(DATA_BASE + 0,  0x0123456789ABCDEFULL);
  ref_mem.write_u64(DATA_BASE + 64, 0x0F1E2D3C4B5A6978ULL);
  RefHart ref{RAM_BASE, {}, 0, false, 0};
  for (int i = 0; i < 10000 && !ref.halted; ++i) ref.step(ref_mem);
  check(ref.halted, "RefHart S5 did not halt");
  uint64_t exp_cksum = ref_mem.read_u64(DATA_BASE + 128 + 16);

  BenchResult single   = run_bench_cfg(h, pod_sel, prog, DATA_BASE, false, true);
  BenchResult fused_rr = run_bench_cfg(h, pod_sel, prog, DATA_BASE, true,  false);
  BenchResult fused_co = run_bench_cfg(h, pod_sel, prog, DATA_BASE, true,  true);

  auto verify_oracle = [&](const BenchResult& r, const char* tag) {
    for (int i = 0; i < 32; ++i) {
      if (r.regs[i] != ref.x[i]) {
        std::fprintf(stderr, "[FAIL] %s S5 (%s) x%d mismatch: got=0x%" PRIx64 " exp=0x%" PRIx64 "\n",
                     name, tag, i, r.regs[i], ref.x[i]);
        std::exit(1);
      }
    }
    check(r.ram_checksum == exp_cksum,
          std::string(name) + " S5 (" + tag + ") RAM checksum mismatch vs RefHart");
  };

  verify_oracle(single,   "Single-Slice");
  verify_oracle(fused_rr, "Fused-NaiveRR");
  verify_oracle(fused_co, "Fused-CoSteer");

  double speedup    = static_cast<double>(single.cycles) / static_cast<double>(fused_co.cycles);
  double rr_speedup = static_cast<double>(single.cycles) / static_cast<double>(fused_rr.cycles);
  double co_gain    = static_cast<double>(fused_rr.cycles) / static_cast<double>(fused_co.cycles);

  std::printf("  [PASS] %s Suite 5 (1xW%u Fused vs 1xW%u Single: %" PRIu64 " vs %" PRIu64
              " cyc => %.3fx [target >= %.2fx]; Naive-RR: %" PRIu64 " cyc (%.3fx), Co-Steer gain=%.3fx;\n"
              "         co_steered=%u, local_byp=%u, remote_stalls=%u vs RR=%u, lsq_fwd=%u, dual_bank_l0_hits=%u)\n",
              name, 2 * base_w, base_w, fused_co.cycles, single.cycles, speedup, min_speedup,
              fused_rr.cycles, rr_speedup, co_gain,
              fused_co.co_steered, fused_co.local_bypass,
              fused_co.remote_stalls, fused_rr.remote_stalls,
              fused_co.lsq_fwds, fused_co.l0_dual_hits);

  check(speedup >= min_speedup,
        std::string(name) + " S5: Speedup below target!");
  check(fused_co.cycles < fused_rr.cycles,
        std::string(name) + " S5: Co-steering did not outperform naive RR!");
  check(fused_co.remote_stalls < fused_rr.remote_stalls,
        std::string(name) + " S5: Co-steering did not reduce remote stalls vs naive RR!");
  check(fused_co.l0_dual_hits > 0,
        std::string(name) + " S5: Expected concurrent dual-bank pa[6] Tile-L0 hits!");
  check(fused_co.lsq_fwds >= static_cast<uint32_t>(ITERS),
        std::string(name) + " S5: Expected pod_lsq_bridge forwards in benchmark!");

  return PodBenchSummary{name, base_w, single, fused_rr, fused_co};
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  auto* dut = new Vtb_pod_fusion_w2_w4_top;
  PodHarness h(dut);

  std::printf("===========================================================================\n");
  std::printf(" Wave 15B-1 Live Pairwise Pod Fusion Verification & Benchmark (`W2` + `W4`)\n");
  std::printf("===========================================================================\n");

  // Run all 5 suites on W2 Pod (`BASE_WIDTH = 1`: 2xW1 <-> W2)
  std::printf("\n--- W2 Pod (`BASE_WIDTH = 1`: 2xW1 <-> W2) ---\n");
  run_suite1_protocol(h, 0, "W2 Pod", 1);
  run_suite2_swmr_coherence(h, 0, "W2 Pod");
  run_suite3_dynamic_transitions(h, 0, "W2 Pod");
  run_suite4_lsq_bridge(h, 0, "W2 Pod");
  PodBenchSummary w2 = run_suite5_speedup(h, 0, "W2 Pod", 1, 1.45);

  // Run all 5 suites on W4 Pod (`BASE_WIDTH = 2`: 2xW2 <-> W4)
  std::printf("\n--- W4 Pod (`BASE_WIDTH = 2`: 2xW2 <-> W4) ---\n");
  run_suite1_protocol(h, 1, "W4 Pod", 2);
  run_suite2_swmr_coherence(h, 1, "W4 Pod");
  run_suite3_dynamic_transitions(h, 1, "W4 Pod");
  run_suite4_lsq_bridge(h, 1, "W4 Pod");
  PodBenchSummary w4 = run_suite5_speedup(h, 1, "W4 Pod", 2, 1.50);

  std::printf("\n===========================================================================\n");
  std::printf(" SUMMARY TABLE (100%% Bit-Exact vs Independent RV64IM Golden Oracle)\n");
  std::printf("---------------------------------------------------------------------------\n");
  std::printf(" Pod    | Mode                | Cycles | Retired |  IPC  | Speedup | RemStl | DualL0\n");
  std::printf("---------------------------------------------------------------------------\n");
  auto print_row = [](const char* pod, const char* mode, const BenchResult& r, uint64_t base_cyc) {
    double ipc = static_cast<double>(r.retired) / static_cast<double>(r.cycles);
    double sp  = static_cast<double>(base_cyc) / static_cast<double>(r.cycles);
    std::printf(" %-6s | %-19s | %6" PRIu64 " | %7u | %5.2f |  %5.3fx | %6u | %6u\n",
                pod, mode, r.cycles, r.retired, ipc, sp, r.remote_stalls, r.l0_dual_hits);
  };
  print_row("W2 Pod", "1xW1 Single-Slice",  w2.single,   w2.single.cycles);
  print_row("W2 Pod", "1xW2 Fused (RR)",    w2.fused_rr, w2.single.cycles);
  print_row("W2 Pod", "1xW2 Fused (CoSt)",  w2.fused_co, w2.single.cycles);
  print_row("W4 Pod", "1xW2 Single-Slice",  w4.single,   w4.single.cycles);
  print_row("W4 Pod", "1xW4 Fused (RR)",    w4.fused_rr, w4.single.cycles);
  print_row("W4 Pod", "1xW4 Fused (CoSt)",  w4.fused_co, w4.single.cycles);
  std::printf("===========================================================================\n");
  std::printf("ALL 10 SUITES PASSED (W2 Pod + W4 Pod: Protocol, SWMR, Split/Fuse/IRQ, LSQ, Speedup)!\n");

  delete dut;
  return 0;
}
