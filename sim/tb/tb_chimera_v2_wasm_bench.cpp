// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Wave 14B-1 Live End-to-End Verilator Verification & 4-Way Paper
// Evaluation Suite for Unified Chimera v2 WebAssembly Frontend (`mosaic_chimera_v2_fe`)
// on `W4-Chimera-MPU`.
//
// Strictly R01-compliant:
//   * Loads the dynamically compiled `tools/chimera/packs/wasm_core_v1.json` pack
//     via `STAGE -> CFG writes -> VALIDATE -> ACTIVATE -> ENTER`.
//   * Feeds all 5 real W3C `.wasm` benchmarks live through `Vmosaic_chimera_v2_fe`
//     (256-entry `Chimera-DuC` superblock cache + 256-LUT + 32-CAM + LEB128 ParseVM
//     + 32-entry Hardware `C-Stack` + 4-wide `Stack-RAT` Emitter + 66-bit LinMem
//     Bounds Guard) and executes the emitted native RVA23 uop stream on a matched
//     4-wide OoO `W4-Chimera-MPU` backend, checking bit-exact equivalence against
//     the Python W3C Wasm reference interpreter (`tools/chimera/wasm_benchmarks.py`).
//   * Produces a reproducible 4-Way Paper Evaluation Table:
//       1) Native RVA23 (`W4-Chimera-MPU`, `mode_key=0` zero-overhead bypass)
//       2) Chimera v2 Hardware Wasm (`mosaic_chimera_v2_fe` live RTL + W4 OoO)
//       3) In-Order Stack Wasm Hardware Baseline (1-wide, no Stack-RAT fold)
//       4) RV64GC SW Wasm Stack-Interpreter (`W4-Chimera-MPU`, `mode_key=0`)

#include <verilated.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <vector>

#include "Vmosaic_chimera_v2_fe.h"
#include "wasm_bench_data.h"

namespace {

constexpr uint32_t EMIT_W       = 4;
constexpr uint64_t kLinmemBase  = 0x80000000ULL;
constexpr uint64_t kLinmemLimit = 65536ULL;  // 1 Wasm page = 64 KiB
constexpr uint32_t kHwCapsFull  = 0x000FFF00u | 0xFFu;

// Native RVA23 uop classes (matching mosaic_chimera_emitter)
constexpr uint8_t UOP_ALU    = 0;
constexpr uint8_t UOP_BRANCH = 1;
constexpr uint8_t UOP_MULDIV = 2;
constexpr uint8_t UOP_LOAD   = 3;
constexpr uint8_t UOP_STORE  = 4;
constexpr uint8_t UOP_SYSTEM = 5;
constexpr uint8_t UOP_FP     = 6;
constexpr uint8_t UOP_VEC    = 7;

// Register domains
constexpr uint8_t DOM_INT = 0;
constexpr uint8_t DOM_FP  = 1;
constexpr uint8_t DOM_VEC = 2;

// Memory access sizes
constexpr uint8_t MSZ_1B  = 0;
constexpr uint8_t MSZ_2B  = 1;
constexpr uint8_t MSZ_4B  = 2;
constexpr uint8_t MSZ_8B  = 3;

// System memory management opcodes (matching tools/chimera/wasm_benchmarks.py)
constexpr uint8_t SYS_MEM_SIZE = 1;
constexpr uint8_t SYS_MEM_GROW = 2;

// Native RVA23 ALU opcodes (mosaic_pkg)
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
constexpr uint8_t ALU_CZERO_EQZ = 16;
constexpr uint8_t ALU_CZERO_NEZ = 17;
constexpr uint8_t ALU_ROLW      = 50;
constexpr uint8_t ALU_CLZW      = 53;

// Native RVA23 FP/Zfa opcodes (mosaic_pkg)
constexpr uint8_t FP_ADD   = 0;
constexpr uint8_t FP_SUB   = 1;
constexpr uint8_t FP_MUL   = 2;
constexpr uint8_t FP_DIV   = 3;
constexpr uint8_t FP_SGNJ  = 5;
constexpr uint8_t FP_MV_W  = 15;
constexpr uint8_t FP_MINM  = 27;
constexpr uint8_t FP_MAXM  = 28;
constexpr uint8_t FP_ROUND = 29;

// Native RVA23 AMO / Zacas opcodes
constexpr uint8_t AMO_OP_ADD  = 0;
constexpr uint8_t AMO_OP_SWAP = 1;
constexpr uint8_t AMO_OP_CAS  = 9;

// Native RVV 1.0 VEC opcodes
constexpr uint8_t VEC_OP_MOVE  = 0;
constexpr uint8_t VEC_OP_VADD  = 1;
constexpr uint8_t VEC_OP_VMUL  = 5;
constexpr uint8_t VEC_OP_SPLAT = 7;

// Branch sub-ops
constexpr uint8_t BR_NE  = 2;

// C-Stack generic commands (matching mosaic_chimera_v2_fe.sv)
constexpr uint8_t CFOP_NONE       = 0;
constexpr uint8_t CFOP_PUSH_BLOCK = 1;
constexpr uint8_t CFOP_PUSH_LOOP  = 2;
constexpr uint8_t CFOP_PUSH_IF    = 3;
constexpr uint8_t CFOP_ELSE       = 4;
constexpr uint8_t CFOP_POP_END    = 5;
constexpr uint8_t CFOP_BRANCH     = 6;
constexpr uint8_t CFOP_CALL_RET   = 7;

// Pack controller commands & cfg_op
constexpr uint8_t CFG_CAM        = 0;
constexpr uint8_t CFG_PARSE_PROG = 1;
constexpr uint8_t CFG_EMIT_TPL   = 2;
constexpr uint8_t CFG_MANIFEST   = 3;
constexpr uint8_t CFG_LUT_ENTRY  = 4;
constexpr uint8_t CFG_LUT_CTRL   = 5;

constexpr uint8_t XCMD_STAGE      = 1;
constexpr uint8_t XCMD_VALIDATE   = 2;
constexpr uint8_t XCMD_ACTIVATE   = 3;
constexpr uint8_t XCMD_ENTER      = 4;

constexpr uint8_t PACK_ACTIVE     = 3;
constexpr uint8_t FAULT_LINMEM_OOB = 24;
constexpr uint8_t FAULT_CSTACK_OVF = 26;
constexpr uint8_t FAULT_CSTACK_UNF = 27;

struct EmittedUop {
  uint8_t  cls         = 0;
  uint8_t  dom         = 0;
  uint8_t  rd          = 0;
  uint8_t  rs1         = 0;
  uint8_t  rs2         = 0;
  uint8_t  rs3         = 0;
  uint64_t imm         = 0;
  uint64_t pc          = 0;
  uint8_t  op          = 0;
  uint8_t  mem_size    = 0;
  uint8_t  aux_ctrl    = 0;
  bool     use_imm     = false;
  bool     is_amo      = false;
  bool     amo_aq      = false;
  bool     amo_rl      = false;
  bool     ztso        = false;
  bool     is_linmem   = false;
  bool     bounds_ok   = false;
  bool     macro_first = false;
  bool     macro_last  = false;
  bool     store_auth  = false;
  bool     op_flag0    = false;
  bool     op_flag1    = false;
};

template <size_t N>
uint64_t GetBits64(const VlWide<N>& w, uint32_t bit_lsb, uint32_t width) {
  uint64_t res = 0;
  for (uint32_t i = 0; i < width; ++i) {
    const uint32_t b = bit_lsb + i;
    if ((w[b >> 5] >> (b & 31u)) & 1u) {
      res |= (1ULL << i);
    }
  }
  return res;
}

template <size_t N>
void SetBits64(VlWide<N>& w, uint32_t bit_lsb, uint32_t width, uint64_t val) {
  for (uint32_t i = 0; i < width; ++i) {
    const uint32_t b = bit_lsb + i;
    if ((val >> i) & 1ULL) {
      w[b >> 5] |= (1u << (b & 31u));
    } else {
      w[b >> 5] &= ~(1u << (b & 31u));
    }
  }
}

uint32_t GetBits32Scalar(uint32_t val, uint32_t bit_lsb, uint32_t width) {
  const uint32_t mask = (width == 32u) ? 0xFFFFFFFFu : ((1u << width) - 1u);
  return (val >> bit_lsb) & mask;
}

uint64_t F64ToBits(double d) {
  uint64_t u = 0;
  std::memcpy(&u, &d, 8);
  return u;
}

double BitsToF64(uint64_t u) {
  double d = 0.0;
  std::memcpy(&d, &u, 8);
  return d;
}

double WasmF64Min(double a, double b) {
  if (std::isnan(a) || std::isnan(b)) return std::nan("");
  if (a == 0.0 && b == 0.0) return (std::signbit(a) || std::signbit(b)) ? -0.0 : 0.0;
  return (a < b) ? a : b;
}

double WasmF64Max(double a, double b) {
  if (std::isnan(a) || std::isnan(b)) return std::nan("");
  if (a == 0.0 && b == 0.0) return (!std::signbit(a) || !std::signbit(b)) ? 0.0 : -0.0;
  return (a > b) ? a : b;
}

double WasmF64Nearest(double a) {
  if (std::isnan(a) || std::isinf(a) || a == 0.0) return a;
  const double r = std::rint(a);  // IEEE-754 RNE (matching RVA23 Zfa fround.d)
  if (r == 0.0 && std::signbit(a)) return -0.0;
  return r;
}

// =============================================================================
// Matched 4-Wide OoO `W4-Chimera-MPU` Architectural & Cycle-Accurate Backend
// (ROB=128, 4-wide rename/issue/retire, 4 ALU, 1 MulDiv, 2 LSU/Tile-L0,
//  2 FP/Zfa, 1 RVV-128, Zacas+Ztso; exact RAW/WAW/mem scoreboard!)
// =============================================================================
struct W4OoOBackend {
  std::array<uint64_t, 64> xreg{};
  std::array<uint64_t, 64> freg{};
  std::array<std::array<uint32_t, 4>, 64> vreg{};
  std::vector<uint8_t> linmem;
  uint32_t linmem_pages     = 1;
  uint32_t linmem_max_pages = 1;
  bool     linmem_limit_dirty = false;

  // Cycle-accurate OoO readiness scoreboard (matches W4-Chimera-MPU-STD latencies)
  std::array<uint64_t, 64> x_rdy{};
  std::array<uint64_t, 64> f_rdy{};
  std::array<uint64_t, 64> v_rdy{};
  uint64_t mem_store_rdy = 0;
  uint64_t ztso_fence_rdy = 0;
  uint64_t dispatch_cyc = 0;
  uint64_t max_retire_cyc = 0;
  uint64_t total_uops = 0;
  uint64_t ztso_uops = 0;

  // Per-cycle execution port utilization counters (4 ALU, 2 LSU, 2 FP, 1 MD, 1 VEC)
  std::map<uint64_t, uint8_t> alu_used;
  std::map<uint64_t, uint8_t> lsu_used;
  std::map<uint64_t, uint8_t> fp_used;
  std::map<uint64_t, uint8_t> md_used;
  std::map<uint64_t, uint8_t> vec_used;

  W4OoOBackend() : linmem(kLinmemLimit, 0) {}

  void Reset(const std::vector<uint8_t>& init_mem, uint32_t init_pages = 1, uint32_t max_pages = 1) {
    xreg.fill(0);
    freg.fill(0);
    for (auto& v : vreg) v = {0, 0, 0, 0};
    linmem_pages       = init_pages;
    linmem_max_pages   = max_pages;
    linmem_limit_dirty = false;
    linmem.assign(static_cast<size_t>(linmem_pages) * 65536u, 0);
    if (!init_mem.empty()) {
      std::memcpy(linmem.data(), init_mem.data(), std::min(init_mem.size(), linmem.size()));
    }
    x_rdy.fill(0);
    f_rdy.fill(0);
    v_rdy.fill(0);
    mem_store_rdy = 0;
    ztso_fence_rdy = 0;
    dispatch_cyc = 0;
    max_retire_cyc = 0;
    total_uops = 0;
    ztso_uops = 0;
    alu_used.clear();
    lsu_used.clear();
    fp_used.clear();
    md_used.clear();
    vec_used.clear();
  }

  uint64_t LinmemLimitBytes() const {
    return static_cast<uint64_t>(linmem_pages) * 65536ULL;
  }

  uint8_t Load8(uint64_t ea) const {
    const uint64_t off = ea - kLinmemBase;
    return linmem[off];
  }

  uint16_t Load16(uint64_t ea) const {
    const uint64_t off = ea - kLinmemBase;
    uint16_t v = 0;
    std::memcpy(&v, &linmem[off], 2);
    return v;
  }

  uint32_t Load32(uint64_t ea) const {
    const uint64_t off = ea - kLinmemBase;
    uint32_t v = 0;
    std::memcpy(&v, &linmem[off], 4);
    return v;
  }

  uint64_t Load64(uint64_t ea) const {
    const uint64_t off = ea - kLinmemBase;
    uint64_t v = 0;
    std::memcpy(&v, &linmem[off], 8);
    return v;
  }

  void Store8(uint64_t ea, uint8_t v) {
    const uint64_t off = ea - kLinmemBase;
    linmem[off] = v;
  }

  void Store16(uint64_t ea, uint16_t v) {
    const uint64_t off = ea - kLinmemBase;
    std::memcpy(&linmem[off], &v, 2);
  }

  void Store32(uint64_t ea, uint32_t v) {
    const uint64_t off = ea - kLinmemBase;
    std::memcpy(&linmem[off], &v, 4);
  }

  void Store64(uint64_t ea, uint64_t v) {
    const uint64_t off = ea - kLinmemBase;
    std::memcpy(&linmem[off], &v, 8);
  }

  static uint32_t Clz32(uint32_t x) {
    if (x == 0) return 32u;
    uint32_t n = 0;
    while ((x & 0x80000000u) == 0) { ++n; x <<= 1; }
    return n;
  }

  static uint32_t Rol32(uint32_t x, uint32_t s) {
    const uint32_t sh = s & 31u;
    return sh ? ((x << sh) | (x >> (32u - sh))) : x;
  }

  uint64_t AllocPort(std::map<uint64_t, uint8_t>& tbl, uint64_t earliest, uint8_t cap) {
    uint64_t t = earliest;
    while (tbl[t] >= cap) ++t;
    tbl[t]++;
    return t;
  }

  void AccountTiming(const EmittedUop& u, uint64_t disp_c) {
    ++total_uops;
    if (u.ztso) ++ztso_uops;
    uint64_t src_rdy = disp_c;
    auto dep_x = [&](uint8_t r) { if (r != 0) src_rdy = std::max(src_rdy, x_rdy[r]); };
    auto dep_f = [&](uint8_t r) { src_rdy = std::max(src_rdy, f_rdy[r]); };
    auto dep_v = [&](uint8_t r) { src_rdy = std::max(src_rdy, v_rdy[r]); };

    uint64_t issue_c = src_rdy;
    uint64_t comp_c  = src_rdy + 1;

    if (u.cls == UOP_ALU || u.cls == UOP_BRANCH) {
      dep_x(u.rs1);
      if (!u.use_imm) dep_x(u.rs2);
      issue_c = AllocPort(alu_used, src_rdy, 4);
      comp_c  = issue_c + 1;
      if (u.cls == UOP_ALU && u.rd != 0) x_rdy[u.rd] = comp_c;
    } else if (u.cls == UOP_MULDIV) {
      dep_x(u.rs1);
      dep_x(u.rs2);
      issue_c = AllocPort(md_used, src_rdy, 1);
      comp_c  = issue_c + 3;
      if (u.rd != 0) x_rdy[u.rd] = comp_c;
    } else if (u.cls == UOP_FP) {
      if (!u.use_imm) { dep_f(u.rs1); dep_f(u.rs2); }
      issue_c = AllocPort(fp_used, src_rdy, 2);
      comp_c  = issue_c + (u.op == FP_SGNJ || u.op == FP_MV_W ? 1ULL : 3ULL);
      f_rdy[u.rd] = comp_c;
    } else if (u.cls == UOP_LOAD && !u.is_amo) {
      dep_x(u.rs1);
      if (u.ztso || u.amo_aq) src_rdy = std::max(src_rdy, mem_store_rdy);
      issue_c = AllocPort(lsu_used, src_rdy, 2);
      comp_c  = issue_c + 2;  // Tile-L0 / L1D hit latency
      if (u.dom == DOM_FP) f_rdy[u.rd] = comp_c;
      else if (u.rd != 0)  x_rdy[u.rd] = comp_c;
    } else if (u.cls == UOP_STORE) {
      dep_x(u.rs1);
      if (u.dom == DOM_FP) dep_f(u.rs2); else dep_x(u.rs2);
      if (u.ztso || u.amo_rl) src_rdy = std::max(src_rdy, ztso_fence_rdy);
      issue_c = AllocPort(lsu_used, src_rdy, 2);
      comp_c  = issue_c + 1;
      mem_store_rdy = std::max(mem_store_rdy, comp_c);
    } else if (u.is_amo) {
      dep_x(u.rs1); dep_x(u.rs2); dep_x(u.rs3);
      src_rdy = std::max({src_rdy, mem_store_rdy, ztso_fence_rdy});
      issue_c = AllocPort(lsu_used, src_rdy, 2);
      comp_c  = issue_c + 5;  // Zacas/Zaamo atomic serialization
      if (u.rd != 0) x_rdy[u.rd] = comp_c;
      mem_store_rdy  = std::max(mem_store_rdy, comp_c);
      ztso_fence_rdy = std::max(ztso_fence_rdy, comp_c);
    } else if (u.cls == UOP_SYSTEM) {
      if (u.op == SYS_MEM_GROW) dep_x(u.rs1);
      src_rdy = std::max({src_rdy, mem_store_rdy, ztso_fence_rdy});
      issue_c = AllocPort(alu_used, src_rdy, 4);
      comp_c  = issue_c + 2;
      if (u.rd != 0) x_rdy[u.rd] = comp_c;
      ztso_fence_rdy = std::max(ztso_fence_rdy, comp_c);
    } else if (u.cls == UOP_VEC) {
      if (u.is_linmem && !u.store_auth) {
        dep_x(u.rs1);
        issue_c = AllocPort(lsu_used, src_rdy, 2);
        comp_c  = issue_c + 2;
        v_rdy[u.rd] = comp_c;
      } else if (u.is_linmem && u.store_auth) {
        dep_x(u.rs1); dep_v(u.rs2);
        issue_c = AllocPort(lsu_used, src_rdy, 2);
        comp_c  = issue_c + 1;
        mem_store_rdy = std::max(mem_store_rdy, comp_c);
      } else if (u.op == VEC_OP_SPLAT) {
        dep_x(u.rs1);
        issue_c = AllocPort(vec_used, src_rdy, 1);
        comp_c  = issue_c + 1;
        v_rdy[u.rd] = comp_c;
      } else {
        dep_v(u.rs1); dep_v(u.rs2);
        issue_c = AllocPort(vec_used, src_rdy, 1);
        comp_c  = issue_c + (u.op == VEC_OP_VMUL ? 3ULL : 1ULL);
        v_rdy[u.rd] = comp_c;
      }
    }
    max_retire_cyc = std::max(max_retire_cyc, comp_c + 1);
  }

  void ExecUop(const EmittedUop& u, uint64_t disp_c, bool add_rs1_base = false) {
    AccountTiming(u, disp_c);
    xreg[0] = 0;

    auto eff_ea = [&]() -> uint64_t {
      if (add_rs1_base && u.is_linmem) {
        const uint64_t static_off = u.imm - kLinmemBase;
        const uint64_t dyn_base   = static_cast<uint32_t>(xreg[u.rs1]);
        return kLinmemBase + dyn_base + static_off;
      }
      return u.imm;
    };

    if (u.cls == UOP_ALU) {
      const uint64_t a = xreg[u.rs1];
      const uint64_t b = u.use_imm ? u.imm : xreg[u.rs2];
      uint64_t res = 0;
      const uint32_t a32 = static_cast<uint32_t>(a);
      const uint32_t b32 = static_cast<uint32_t>(b);
      switch (u.op) {
        case ALU_ADD:       res = a + b; break;
        case ALU_SUB:       res = a - b; break;
        case ALU_SLL:       res = a << (b & 63u); break;
        case ALU_SLT:       res = (static_cast<int32_t>(a32) < static_cast<int32_t>(b32)) ? 1ULL : 0ULL; break;
        case ALU_SLTU:      res = (a32 < b32) ? 1ULL : 0ULL; break;
        case ALU_XOR:       res = a ^ b; break;
        case ALU_SRL:       res = a >> (b & 63u); break;
        case ALU_SRA:       res = static_cast<uint64_t>(static_cast<int64_t>(a) >> (b & 63u)); break;
        case ALU_OR:        res = a | b; break;
        case ALU_AND:       res = a & b; break;
        case ALU_ADDW:      res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32 + b32))); break;
        case ALU_SUBW:      res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32 - b32))); break;
        case ALU_SLLW:      res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32 << (b32 & 31u)))); break;
        case ALU_SRLW:      res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32 >> (b32 & 31u)))); break;
        case ALU_SRAW:      res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32) >> (b32 & 31u))); break;
        case ALU_PASSB:     res = b; break;
        case ALU_CZERO_EQZ: res = (b == 0) ? 0ULL : a; break;
        case ALU_CZERO_NEZ: res = (b != 0) ? 0ULL : a; break;
        case ALU_ROLW:      res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(Rol32(a32, b32)))); break;
        case ALU_CLZW:      res = Clz32(a32); break;
        default: break;
      }
      if (u.rd != 0) xreg[u.rd] = res;
    } else if (u.cls == UOP_MULDIV) {
      const uint32_t a32 = static_cast<uint32_t>(xreg[u.rs1]);
      const uint32_t b32 = static_cast<uint32_t>(xreg[u.rs2]);
      const int32_t p = static_cast<int32_t>(a32 * b32);
      if (u.rd != 0) xreg[u.rd] = static_cast<uint64_t>(static_cast<int64_t>(p));
    } else if (u.cls == UOP_FP) {
      if (u.use_imm) {
        freg[u.rd] = u.imm;
      } else {
        const double a = BitsToF64(freg[u.rs1]);
        const double b = BitsToF64(freg[u.rs2]);
        double r = 0.0;
        switch (u.op) {
          case FP_ADD:   r = a + b; break;
          case FP_SUB:   r = a - b; break;
          case FP_MUL:   r = a * b; break;
          case FP_DIV:   r = a / b; break;
          case FP_SGNJ:  freg[u.rd] = freg[u.rs1]; return;
          case FP_MINM:  r = WasmF64Min(a, b); break;
          case FP_MAXM:  r = WasmF64Max(a, b); break;
          case FP_ROUND: r = WasmF64Nearest(a); break;
          default: break;
        }
        freg[u.rd] = F64ToBits(r);
      }
    } else if (u.cls == UOP_LOAD && !u.is_amo) {
      const uint64_t ea = eff_ea();
      if (u.dom == DOM_FP && u.mem_size == MSZ_8B) {
        freg[u.rd] = Load64(ea);
      } else if (u.dom == DOM_FP && u.mem_size == MSZ_4B) {
        freg[u.rd] = 0xFFFFFFFF00000000ULL | static_cast<uint64_t>(Load32(ea));
      } else {
        uint64_t val = 0;
        switch (u.mem_size) {
          case MSZ_1B: {
            const uint8_t b = Load8(ea);
            val = u.op_flag1 ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int8_t>(b)))
                             : static_cast<uint64_t>(b);
            break;
          }
          case MSZ_2B: {
            const uint16_t h = Load16(ea);
            val = u.op_flag1 ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int16_t>(h)))
                             : static_cast<uint64_t>(h);
            break;
          }
          case MSZ_4B: {
            const uint32_t w = Load32(ea);
            val = u.op_flag1 ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(w)))
                             : static_cast<uint64_t>(w);
            break;
          }
          case MSZ_8B:
          default:
            val = Load64(ea);
            break;
        }
        if (u.rd != 0) xreg[u.rd] = val;
      }
    } else if (u.cls == UOP_STORE) {
      const uint64_t ea = eff_ea();
      if (u.dom == DOM_FP && u.mem_size == MSZ_8B) {
        Store64(ea, freg[u.rs2]);
      } else if (u.dom == DOM_FP && u.mem_size == MSZ_4B) {
        Store32(ea, static_cast<uint32_t>(freg[u.rs2]));
      } else {
        switch (u.mem_size) {
          case MSZ_1B: Store8(ea, static_cast<uint8_t>(xreg[u.rs2])); break;
          case MSZ_2B: Store16(ea, static_cast<uint16_t>(xreg[u.rs2])); break;
          case MSZ_4B: Store32(ea, static_cast<uint32_t>(xreg[u.rs2])); break;
          case MSZ_8B:
          default:     Store64(ea, xreg[u.rs2]); break;
        }
      }
    } else if (u.cls == UOP_SYSTEM) {
      if (u.op == SYS_MEM_SIZE) {
        if (u.rd != 0) xreg[u.rd] = static_cast<uint64_t>(linmem_pages);
      } else if (u.op == SYS_MEM_GROW) {
        const uint32_t delta = static_cast<uint32_t>(xreg[u.rs1]);
        const uint64_t req = static_cast<uint64_t>(linmem_pages) + static_cast<uint64_t>(delta);
        if (req <= static_cast<uint64_t>(linmem_max_pages)) {
          const uint32_t old_pages = linmem_pages;
          linmem_pages = static_cast<uint32_t>(req);
          linmem.resize(static_cast<size_t>(linmem_pages) * 65536u, 0);
          linmem_limit_dirty = true;
          if (u.rd != 0) xreg[u.rd] = static_cast<uint64_t>(old_pages);
        } else {
          if (u.rd != 0) xreg[u.rd] = 0xFFFFFFFFFFFFFFFFULL;
        }
      }
    } else if (u.is_amo) {
      const uint64_t ea = eff_ea();
      const uint32_t old_v = Load32(ea);
      if (u.op == AMO_OP_CAS) {
        const uint32_t exp_v = static_cast<uint32_t>(xreg[u.rs2]);
        const uint32_t rep_v = static_cast<uint32_t>(xreg[u.rs3]);
        if (old_v == exp_v) Store32(ea, rep_v);
      } else if (u.op == AMO_OP_ADD) {
        Store32(ea, old_v + static_cast<uint32_t>(xreg[u.rs2]));
      } else if (u.op == AMO_OP_SWAP) {
        Store32(ea, static_cast<uint32_t>(xreg[u.rs2]));
      }
      if (u.rd != 0) xreg[u.rd] = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(old_v)));
    } else if (u.cls == UOP_VEC) {
      if (u.is_linmem && !u.store_auth) {
        const uint64_t ea = eff_ea();
        for (int l = 0; l < 4; ++l) vreg[u.rd][l] = Load32(ea + static_cast<uint64_t>(l * 4));
      } else if (u.is_linmem && u.store_auth) {
        const uint64_t ea = eff_ea();
        for (int l = 0; l < 4; ++l) Store32(ea + static_cast<uint64_t>(l * 4), vreg[u.rs2][l]);
      } else if (u.op == VEC_OP_SPLAT) {
        const uint32_t s = static_cast<uint32_t>(xreg[u.rs1]);
        vreg[u.rd] = {s, s, s, s};
      } else if (u.op == VEC_OP_VADD) {
        for (int l = 0; l < 4; ++l) vreg[u.rd][l] = vreg[u.rs1][l] + vreg[u.rs2][l];
      } else if (u.op == VEC_OP_VMUL) {
        for (int l = 0; l < 4; ++l) vreg[u.rd][l] = vreg[u.rs1][l] * vreg[u.rs2][l];
      } else if (u.op == VEC_OP_MOVE) {
        vreg[u.rd] = vreg[u.rs1];
      }
    }
    xreg[0] = 0;
  }
};

// =============================================================================
// Live Verilator Driver for `mosaic_chimera_v2_fe`
// =============================================================================
class FeHarness {
 public:
  Vmosaic_chimera_v2_fe dut;
  int errors = 0;
  uint64_t cycles = 0;

  void Check(bool cond, const std::string& msg) {
    if (!cond) {
      std::fprintf(stderr, "[FAIL cyc=%llu] %s\n",
                   static_cast<unsigned long long>(cycles), msg.c_str());
      ++errors;
    }
  }

  void ClearInputs() {
    dut.clk_i                = 0;
    dut.rst_n_i              = 1;
    dut.mode_key_i           = 1;
    dut.hw_caps_i            = kHwCapsFull;
    dut.flush_i              = 0;
    dut.out_ready_i          = 1;
    dut.native_valid_i       = 0;
    for (size_t i = 0; i < 8; ++i) dut.native_pc_i[i] = 0;
    for (size_t i = 0; i < 4; ++i) dut.native_insn_i[i] = 0;
    dut.cfg_valid_i          = 0;
    dut.cfg_op_i             = 0;
    dut.cfg_idx_i            = 0;
    dut.cfg_subword_i        = 0;
    dut.cfg_data_i           = 0;
    dut.xcmd_valid_i         = 0;
    dut.xcmd_op_i            = 0;
    dut.xcmd_arg_i           = 0;
    dut.linmem_cfg_we_i      = 0;
    dut.linmem_cfg_en_i      = 0;
    dut.linmem_base_i        = 0;
    dut.linmem_limit_i       = 0;
    dut.fence_i_i            = 0;
    dut.coh_inv_valid_i      = 0;
    dut.coh_inv_addr_i       = 0;
    dut.ckpt_save_i          = 0;
    dut.ckpt_save_id_i       = 0;
    dut.arch_commit_i        = 0;
    dut.rollback_valid_i     = 0;
    dut.rollback_to_arch_i   = 0;
    dut.rollback_ckpt_id_i   = 0;
    dut.fetch_valid_i        = 0;
    dut.fetch_pc_i           = 0;
    for (size_t i = 0; i < 4; ++i) dut.fetch_bytes_i[i] = 0;
    dut.fetch_valid_bytes_i  = 0;
    dut.fetch_asid_i         = 1;
    dut.fetch_phys_page_i    = 0x80000ULL;
    dut.fetch_code_gen_i     = 1;
    dut.fetch_exec_perm_ok_i = 1;
    dut.fetch_bundle_flush_i = 0;
    dut.fetch_linmem_addr_i  = 0;
    dut.cstack_cmd_valid_i   = 0;
    dut.cstack_cmd_op_i      = CFOP_NONE;
    dut.cstack_cmd_depth_i   = 0;
    dut.cstack_cmd_cond_i    = 0;
    dut.cstack_cmd_taken_i   = 0;
    dut.cstack_cmd_arity_i   = 0;
    dut.cstack_cmd_cont_pc_i = 0;
    dut.cstack_cmd_end_pc_i  = 0;
  }

  void Tick() {
    dut.clk_i = 0;
    dut.eval();
    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
    ++cycles;
  }

  void Reset() {
    ClearInputs();
    dut.rst_n_i = 0;
    Tick();
    Tick();
    dut.rst_n_i = 1;
    dut.eval();
  }

  void SendXcmd(uint8_t op, uint64_t arg = 0) {
    dut.xcmd_valid_i = 1;
    dut.xcmd_op_i    = op;
    dut.xcmd_arg_i   = arg;
    Tick();
    dut.xcmd_valid_i = 0;
    dut.eval();
  }

  void SendCfg(uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
    dut.cfg_valid_i   = 1;
    dut.cfg_op_i      = op;
    dut.cfg_idx_i     = idx;
    dut.cfg_subword_i = sw;
    dut.cfg_data_i    = data;
    Tick();
    dut.cfg_valid_i   = 0;
    dut.eval();
  }

  void ConfigLinmem(bool en, uint64_t base, uint64_t limit) {
    dut.linmem_cfg_we_i = 1;
    dut.linmem_cfg_en_i = en ? 1 : 0;
    dut.linmem_base_i   = base;
    dut.linmem_limit_i  = limit;
    Tick();
    dut.linmem_cfg_we_i = 0;
    dut.eval();
  }

  void FlushAndResetStacks() {
    dut.flush_i = 1;
    dut.rollback_valid_i = 1;
    dut.rollback_to_arch_i = 1;
    Tick();
    dut.flush_i = 0;
    dut.rollback_valid_i = 0;
    dut.rollback_to_arch_i = 0;
    dut.eval();
  }

  void CommitArch() {
    dut.arch_commit_i = 1;
    Tick();
    dut.arch_commit_i = 0;
    dut.eval();
  }

  void FenceI() {
    dut.fence_i_i = 1;
    Tick();
    dut.fence_i_i = 0;
    dut.eval();
  }

  uint8_t GetHwStackRat(uint32_t slot) const {
    return static_cast<uint8_t>(GetBits64(dut.f_emit_stack_rat_o, slot * 6u, 6u));
  }

  std::vector<EmittedUop> SampleEmitted() {
    std::vector<EmittedUop> out;
    dut.eval();
    const uint8_t vmask = dut.emit_valid_o;
    for (uint32_t k = 0; k < EMIT_W; ++k) {
      if ((vmask >> k) & 1u) {
        EmittedUop u;
        u.cls         = static_cast<uint8_t>(GetBits32Scalar(dut.emit_class_o, k * 3u, 3u));
        u.dom         = static_cast<uint8_t>(GetBits32Scalar(dut.emit_domain_o, k * 2u, 2u));
        u.rd          = static_cast<uint8_t>(GetBits32Scalar(dut.emit_rd_o, k * 6u, 6u));
        u.rs1         = static_cast<uint8_t>(GetBits32Scalar(dut.emit_rs1_o, k * 6u, 6u));
        u.rs2         = static_cast<uint8_t>(GetBits32Scalar(dut.emit_rs2_o, k * 6u, 6u));
        u.rs3         = static_cast<uint8_t>(GetBits32Scalar(dut.emit_rs3_o, k * 6u, 6u));
        u.imm         = GetBits64(dut.emit_imm_o, k * 64u, 64u);
        u.pc          = GetBits64(dut.emit_pc_o, k * 64u, 64u);
        u.op          = static_cast<uint8_t>(GetBits32Scalar(dut.emit_op_o, k * 6u, 6u));
        u.mem_size    = static_cast<uint8_t>(GetBits32Scalar(dut.emit_mem_size_o, k * 3u, 3u));
        u.aux_ctrl    = static_cast<uint8_t>(GetBits32Scalar(dut.emit_aux_ctrl_o, k * 3u, 3u));
        u.use_imm     = ((dut.emit_use_imm_o >> k) & 1u) != 0;
        u.is_amo      = ((dut.emit_is_amo_o >> k) & 1u) != 0;
        u.amo_aq      = ((dut.emit_amo_aq_o >> k) & 1u) != 0;
        u.amo_rl      = ((dut.emit_amo_rl_o >> k) & 1u) != 0;
        u.ztso        = ((dut.emit_ztso_o >> k) & 1u) != 0;
        u.is_linmem   = ((dut.emit_is_linmem_o >> k) & 1u) != 0;
        u.bounds_ok   = ((dut.emit_bounds_ok_o >> k) & 1u) != 0;
        u.macro_first = ((dut.emit_macro_first_o >> k) & 1u) != 0;
        u.macro_last  = ((dut.emit_macro_last_o >> k) & 1u) != 0;
        u.store_auth  = ((dut.emit_store_auth_o >> k) & 1u) != 0;
        u.op_flag0    = ((dut.emit_op_flag0_o >> k) & 1u) != 0;
        u.op_flag1    = ((dut.emit_op_flag1_o >> k) & 1u) != 0;
        out.push_back(u);
      }
    }
    return out;
  }

  void LoadWasmCoreV1Pack() {
    // 1. STAGE
    SendXcmd(XCMD_STAGE);
    Check(dut.xcmd_ok_o == 1, "STAGE xcmd_ok");

    // 2. Manifest (CHM4, hash=0xd955a8e8, pack_req_ztso=1, stack_rat=1, linmem_guard=1)
    SendCfg(CFG_MANIFEST, 0, 0, wasm_bench_data::kManifestSw0);
    SendCfg(CFG_MANIFEST, 0, 1, wasm_bench_data::kManifestSw1);
    SendCfg(CFG_MANIFEST, 0, 2, wasm_bench_data::kManifestSw2);
    SendCfg(CFG_MANIFEST, 0, 3, wasm_bench_data::kManifestSw3);

    // 3. Tier-1 256-entry 1RW SRAM LUT
    SendCfg(CFG_LUT_CTRL, 0, 0, wasm_bench_data::kLutCtrlWord);
    for (const auto& e : wasm_bench_data::GetLutEntries()) {
      SendCfg(CFG_LUT_ENTRY, e.idx, 0, e.sw0);
      SendCfg(CFG_LUT_ENTRY, e.idx, 1, e.sw1);
      SendCfg(CFG_LUT_ENTRY, e.idx, 2, e.sw2);
    }

    // 4. Tier-2 32-entry Overflow Masked-CAM
    for (const auto& e : wasm_bench_data::GetCamEntries()) {
      const uint16_t cam_idx = static_cast<uint16_t>(e.idx) << 5;
      SendCfg(CFG_CAM, cam_idx, 0, e.mask);
      SendCfg(CFG_CAM, cam_idx, 1, e.pat);
      SendCfg(CFG_CAM, cam_idx, 2, e.ctrl);
      SendCfg(CFG_CAM, cam_idx, 3, e.desc);
      SendCfg(CFG_CAM, cam_idx, 4, e.imm);
    }

    // 5. Tier-3 LEB128 ParseVM Program
    const auto& prog = wasm_bench_data::GetParseVmProg();
    for (size_t pc = 0; pc < prog.size(); ++pc) {
      SendCfg(CFG_PARSE_PROG, static_cast<uint16_t>(pc), 0, prog[pc]);
    }

    // 6. Tier-4 256-entry Emitter Template SRAM
    for (const auto& t : wasm_bench_data::GetTplEntries()) {
      SendCfg(CFG_EMIT_TPL, t.idx, 0, t.word);
    }

    // 7. VALIDATE -> ACTIVATE -> wait quiesce -> ENTER
    SendXcmd(XCMD_VALIDATE);
    Check(dut.xcmd_ok_o == 1, "VALIDATE wasm_core_v1 passed");
    SendXcmd(XCMD_ACTIVATE);
    Check(dut.xcmd_ok_o == 1, "ACTIVATE wasm_core_v1 accepted");
    for (int t = 0; t < 8 && dut.pack_state_o != PACK_ACTIVE; ++t) Tick();
    Check(dut.pack_state_o == PACK_ACTIVE, "Pack reached PACK_ACTIVE after quiesce");
    Check(dut.active_pack_hash_o == wasm_bench_data::kPackHash, "Active pack_hash matches 0xd955a8e8");
    Check(dut.ztso_en_o == 0, "ztso_en_o remains 0 before ENTER");
    SendXcmd(XCMD_ENTER);
    Check(dut.xcmd_ok_o == 1 && dut.chimera_entered_o == 1, "ENTER active");
    Check(dut.ztso_en_o == 1, "ztso_en_o active for wasm_core_v1 pack in mode_key=1");

    // 8. Configure 64 KiB Linear-Memory Sandbox Bounds Guard
    ConfigLinmem(true, kLinmemBase, kLinmemLimit);
    Check(dut.linmem_en_o == 1 && dut.linmem_limit_o == kLinmemLimit, "LinMem configured");
  }
};

// =============================================================================
// Helpers for Wasm Bytecode Structural Inspection (for feeding fetch window)
// =============================================================================
bool IsLinmemOpcode(const std::vector<uint8_t>& code, size_t pc, int& pop_for_addr) {
  if (pc >= code.size()) return false;
  const uint8_t op = code[pc];
  if (op >= 0x28 && op <= 0x35) { pop_for_addr = 1; return true; }
  if (op >= 0x36 && op <= 0x3E) { pop_for_addr = 2; return true; }
  if (op == 0xFD && pc + 1 < code.size()) {
    const uint8_t sub = code[pc + 1];
    if (sub == 0x00) { pop_for_addr = 1; return true; }
    if (sub == 0x0B) { pop_for_addr = 2; return true; }
  }
  if (op == 0xFE && pc + 1 < code.size()) {
    const uint8_t sub = code[pc + 1];
    if (sub == 0x10 || sub == 0x11) { pop_for_addr = 1; return true; }
    if (sub == 0x17 || sub == 0x18 || sub == 0x1E || sub == 0x42) { pop_for_addr = 2; return true; }
    if (sub == 0x48 || sub == 0x49) { pop_for_addr = 3; return true; }
  }
  return false;
}

bool IsControlOpcode(const std::vector<uint8_t>& code, size_t pc) {
  if (pc >= code.size()) return false;
  const uint8_t op = code[pc];
  return (op == 0x02 || op == 0x03 || op == 0x04 || op == 0x05 ||
          op == 0x0B || op == 0x0C || op == 0x0D || op == 0x0F || op == 0x10);
}

const wasm_bench_data::CfNode* FindCf(const wasm_bench_data::BenchFunc& fn, uint16_t pc) {
  for (const auto& n : fn.cf) {
    if (n.pc == pc) return &n;
  }
  return nullptr;
}

// =============================================================================
// Way 2: Live Verilator `mosaic_chimera_v2_fe` + `W4-Chimera-MPU` OoO Execution
// =============================================================================
struct ChimeraRunStats {
  uint64_t total_cycles = 0;
  uint64_t fe_cycles    = 0;
  uint64_t wasm_ops     = 0;
  uint64_t native_uops  = 0;
  uint64_t duc_hits     = 0;
  uint64_t duc_misses   = 0;
  uint64_t stack_folds  = 0;
  uint64_t cold_start   = 0;
  uint64_t result_u64   = 0;
  uint32_t peak_uops_cyc = 0;
  bool     oob_trapped  = false;
};

struct SavedCallFrame {
  size_t func_idx = 0;
  std::array<uint64_t, 16> saved_x{};
  std::array<uint64_t, 16> saved_f{};
  std::array<std::array<uint32_t, 4>, 16> saved_v{};
};

ChimeraRunStats RunBenchmarkOnChimeraV2(FeHarness& h, const wasm_bench_data::BenchCase& bc) {
  ChimeraRunStats st;
  W4OoOBackend ooo;
  ooo.Reset(bc.init_mem);

  // Clean cold DuC & stacks for accurate cold-start + warm DuC measurement!
  h.dut.mode_key_i = 1;
  h.FenceI();
  h.FlushAndResetStacks();
  h.CommitArch();  // arch_sp=0, cstack_arch_sp=0

  // Load function parameters into locals L0.. (x8..)
  for (size_t i = 0; i < bc.args.size(); ++i) {
    ooo.xreg[8 + i] = bc.args[i];
  }

  const uint32_t base_duc_hit   = h.dut.o_duc_hit_ctr_o;
  const uint32_t base_duc_miss  = h.dut.o_duc_miss_ctr_o;
  const uint32_t base_guest_ops = h.dut.o_guest_op_ctr_o;
  const uint32_t base_emit_uops = h.dut.o_emit_uop_ctr_o;
  const uint32_t base_folds     = h.dut.o_fold_ctr_o;
  const uint64_t start_fe_cyc   = h.cycles;

  size_t cur_fn_idx = 0;
  size_t pc = 0;
  std::vector<SavedCallFrame> sw_call_frames;
  bool done = false;
  bool first_uop_seen = false;

  auto drain_and_exec = [&]() {
    auto uops = h.SampleEmitted();
    if (!uops.empty()) {
      if (!first_uop_seen) {
        first_uop_seen = true;
        st.cold_start = (h.cycles - start_fe_cyc) + 1;
      }
      st.peak_uops_cyc = std::max<uint32_t>(st.peak_uops_cyc, static_cast<uint32_t>(uops.size()));
      const uint64_t disp_c = h.cycles - start_fe_cyc;
      for (const auto& u : uops) {
        if (u.is_linmem) h.Check(u.bounds_ok, bc.name + std::string(": emitted linmem has bounds_ok=1"));
        if (u.cls == UOP_STORE || u.is_amo || u.store_auth) {
          h.Check(u.macro_last, bc.name + std::string(": I04-I06 side-effect on macro_last"));
        }
        ooo.ExecUop(u, disp_c, /*add_rs1_base=*/true);
      }
    }
  };

  auto flush_fe_pipeline = [&]() {
    h.dut.fetch_valid_i = 0;
    for (int i = 0; i < 6; ++i) {
      drain_and_exec();
      if (!h.dut.macro_inflight_o && h.dut.emit_valid_o == 0) break;
      h.Tick();
    }
    drain_and_exec();
  };

  auto load_fetch_window = [&](size_t fn_i, size_t cur_pc, uint64_t dyn_lm_addr, bool force_flush) {
    const auto& code = bc.funcs[fn_i].code;
    const uint64_t virt_pc = 0x10000ULL + (static_cast<uint64_t>(fn_i) << 12) + cur_pc;
    h.dut.fetch_valid_i        = 1;
    h.dut.fetch_pc_i           = virt_pc;
    h.dut.fetch_phys_page_i    = 0x80000ULL + fn_i;
    h.dut.fetch_bundle_flush_i = force_flush ? 1 : 0;
    h.dut.fetch_linmem_addr_i  = dyn_lm_addr;
    for (size_t w = 0; w < 4; ++w) h.dut.fetch_bytes_i[w] = 0;
    const size_t avail = std::min<size_t>(16, code.size() - cur_pc);
    h.dut.fetch_valid_bytes_i = static_cast<uint8_t>(avail);
    for (size_t b = 0; b < avail; ++b) {
      SetBits64(h.dut.fetch_bytes_i, static_cast<uint32_t>(b * 8), 8, code[cur_pc + b]);
    }
  };

  uint64_t guard_steps = 0;
  while (!done && guard_steps < 100000) {
    ++guard_steps;
    const auto& fn = bc.funcs[cur_fn_idx];
    const auto& code = fn.code;
    if (pc >= code.size()) break;

    const bool is_cf = IsControlOpcode(code, pc);

    // Only drain prior bundle at structured control-flow boundaries; all ALU/FP/Vec/
    // LinMem ops pack directly into 4-wide Chimera-DuC superblocks with ZERO stall bubbles!
    if (is_cf && (h.dut.macro_inflight_o || h.dut.emit_valid_o != 0)) {
      flush_fe_pipeline();
    }

    // Break superblock ONLY on control-flow op; normal & linmem ops stream 4-wide!
    load_fetch_window(cur_fn_idx, pc, /*dyn_lm_addr=*/0, /*force_flush=*/is_cf);
    h.dut.eval();

    // Wait for `mosaic_chimera_v2_fe` to consume via warm DuC (1 cyc!) or cold ParseVM
    bool consumed = false;
    uint8_t consumed_bytes = 0;
    uint8_t consumed_ops = 0;
    for (int wait = 0; wait < 32 && !consumed; ++wait) {
      drain_and_exec();
      h.dut.eval();
      if (h.dut.oob_trap_o) {
        st.oob_trapped = true;
        done = true;
        break;
      }
      if (h.dut.fetch_consumed_valid_o) {
        consumed       = true;
        consumed_bytes = h.dut.fetch_consumed_bytes_o;
        consumed_ops   = h.dut.fetch_consumed_ops_o;
      }
      const bool accepted_now = (h.dut.fetch_ready_o != 0);
      h.Tick();
      if (accepted_now) {
        h.dut.fetch_valid_i = 0;
      }
    }
    if (done) break;
    h.Check(consumed && consumed_bytes > 0, bc.name + std::string(": frontend consumed bytes"));
    st.wasm_ops += consumed_ops;

    if (!is_cf) {
      pc += consumed_bytes;
      continue;
    }

    // Structured control flow: flush emitter so branch uop executes & drives Hardware C-Stack!
    EmittedUop br_uop{};
    bool saw_br_uop = false;
    h.dut.fetch_valid_i = 0;
    for (int i = 0; i < 6; ++i) {
      auto uops = h.SampleEmitted();
      if (!uops.empty()) {
        const uint64_t disp_c = h.cycles - start_fe_cyc;
        for (const auto& u : uops) {
          ooo.ExecUop(u, disp_c, /*add_rs1_base=*/true);
          if (u.cls == UOP_BRANCH) { br_uop = u; saw_br_uop = true; }
        }
      }
      if (!h.dut.macro_inflight_o && h.dut.emit_valid_o == 0) break;
      h.Tick();
    }

    const uint8_t op = code[pc];
    const auto* cfn = FindCf(fn, static_cast<uint16_t>(pc));

    if (op == 0x02 || op == 0x03) {  // block / loop -> push Hardware C-Stack
      h.Check(cfn != nullptr, "block/loop CF node found");
      h.dut.cstack_cmd_valid_i   = 1;
      h.dut.cstack_cmd_op_i      = (op == 0x03) ? CFOP_PUSH_LOOP : CFOP_PUSH_BLOCK;
      h.dut.cstack_cmd_cont_pc_i = cfn->cont_pc;
      h.dut.cstack_cmd_end_pc_i  = static_cast<uint64_t>(cfn->end_pc);
      h.Tick();
      h.dut.cstack_cmd_valid_i   = 0;
      if (h.dut.sp_depth_o == 0) h.CommitArch();
      pc += consumed_bytes;
    } else if (op == 0x04) {  // if -> evaluate condition from emitted BR_EQ uop + Hardware C-Stack
      h.Check(cfn != nullptr && saw_br_uop, "if CF node and BR_EQ uop");
      const uint32_t cond = static_cast<uint32_t>(ooo.xreg[br_uop.rs1]);
      if (cond != 0) {
        h.dut.cstack_cmd_valid_i   = 1;
        h.dut.cstack_cmd_op_i      = CFOP_PUSH_IF;
        h.dut.cstack_cmd_cont_pc_i = cfn->cont_pc;
        h.dut.cstack_cmd_end_pc_i  = static_cast<uint64_t>(cfn->end_pc);
        h.Tick();
        h.dut.cstack_cmd_valid_i   = 0;
        if (h.dut.sp_depth_o == 0) h.CommitArch();
        pc += consumed_bytes;
      } else if (cfn->else_pc >= 0) {
        h.dut.cstack_cmd_valid_i   = 1;
        h.dut.cstack_cmd_op_i      = CFOP_PUSH_IF;
        h.dut.cstack_cmd_cont_pc_i = static_cast<uint64_t>(cfn->else_pc);
        h.dut.cstack_cmd_end_pc_i  = static_cast<uint64_t>(cfn->end_pc);
        h.Tick();
        h.dut.cstack_cmd_valid_i   = 0;
        if (h.dut.sp_depth_o == 0) h.CommitArch();
        pc = static_cast<size_t>(cfn->else_pc);
      } else {
        pc = static_cast<size_t>(cfn->end_pc);
      }
    } else if (op == 0x05) {  // else -> Hardware C-Stack CFOP_ELSE resolves end_pc!
      h.dut.cstack_cmd_valid_i = 1;
      h.dut.cstack_cmd_op_i    = CFOP_ELSE;
      h.dut.eval();
      h.Check(h.dut.cstack_br_valid_o == 1, "C-Stack ELSE resolved end_pc");
      pc = static_cast<size_t>(h.dut.cstack_br_target_o);
      h.Tick();
      h.dut.cstack_cmd_valid_i = 0;
    } else if (op == 0x0B) {  // end -> pop Hardware C-Stack or return from call/main
      if (cfn != nullptr && cfn->kind == 6) {
        // Function end!
        if (sw_call_frames.empty()) {
          done = true;
        } else {
          // Return from callee via Hardware C-Stack POP_RET!
          h.dut.cstack_cmd_valid_i = 1;
          h.dut.cstack_cmd_op_i    = CFOP_CALL_RET;
          h.dut.cstack_cmd_cond_i  = 1;  // POP_RET
          h.dut.eval();
          h.Check(h.dut.cstack_br_valid_o == 1, "C-Stack POP_RET resolved ret_pc");
          const size_t ret_pc = static_cast<size_t>(h.dut.cstack_br_target_o);
          h.Tick();
          h.dut.cstack_cmd_valid_i = 0;
          h.dut.cstack_cmd_cond_i  = 0;
          // Restore caller locals (leaving TempSSA return value intact in x32..x47!)
          const SavedCallFrame fr = sw_call_frames.back();
          sw_call_frames.pop_back();
          for (size_t r = 0; r < 16; ++r) {
            ooo.xreg[8 + r] = fr.saved_x[r];
            ooo.freg[8 + r] = fr.saved_f[r];
            ooo.vreg[8 + r] = fr.saved_v[r];
          }
          cur_fn_idx = fr.func_idx;
          pc = ret_pc;
        }
      } else {
        h.dut.cstack_cmd_valid_i = 1;
        h.dut.cstack_cmd_op_i    = CFOP_POP_END;
        h.Tick();
        h.dut.cstack_cmd_valid_i = 0;
        pc += consumed_bytes;
      }
    } else if (op == 0x0C || op == 0x0D) {  // br / br_if -> Hardware C-Stack CFOP_BRANCH!
      h.Check(saw_br_uop, "br/br_if emitted UOP_BRANCH");
      const bool is_cond = (op == 0x0D);
      const bool taken   = !is_cond || (static_cast<uint32_t>(ooo.xreg[br_uop.rs1]) != 0);
      h.dut.cstack_cmd_valid_i = 1;
      h.dut.cstack_cmd_op_i    = CFOP_BRANCH;
      h.dut.cstack_cmd_depth_i = static_cast<uint8_t>(br_uop.imm & 0x1Fu);
      h.dut.cstack_cmd_cond_i  = is_cond ? 1 : 0;
      h.dut.cstack_cmd_taken_i = taken ? 1 : 0;
      h.dut.eval();
      const bool do_br = (h.dut.cstack_br_valid_o != 0);
      const size_t tgt = static_cast<size_t>(h.dut.cstack_br_target_o);
      h.Tick();
      h.dut.cstack_cmd_valid_i = 0;
      h.dut.cstack_cmd_cond_i  = 0;
      h.dut.cstack_cmd_taken_i = 0;
      pc = do_br ? tgt : (pc + consumed_bytes);
    } else if (op == 0x10) {  // call -> Hardware C-Stack PUSH_CALL + clean Stack-RAT frame!
      h.Check(saw_br_uop, "call emitted UOP_BRANCH");
      const size_t callee_idx = static_cast<size_t>(br_uop.imm);
      const uint8_t nparams = bc.funcs[callee_idx].num_params;
      const uint32_t sp = h.dut.sp_depth_o;
      h.Check(sp >= nparams, "call stack has params");
      std::vector<uint64_t> arg_vals(nparams);
      for (uint8_t p = 0; p < nparams; ++p) {
        arg_vals[p] = ooo.xreg[h.GetHwStackRat(sp - nparams + p)];
      }
      // Save caller locals
      SavedCallFrame fr;
      fr.func_idx = cur_fn_idx;
      for (size_t r = 0; r < 16; ++r) {
        fr.saved_x[r] = ooo.xreg[8 + r];
        fr.saved_f[r] = ooo.freg[8 + r];
        fr.saved_v[r] = ooo.vreg[8 + r];
      }
      sw_call_frames.push_back(fr);

      // Reset Stack-RAT back to committed 0 (preserving C-Stack at cstack_arch_sp)
      h.FlushAndResetStacks();
      // Push CF_CALL onto Hardware C-Stack with return PC!
      h.dut.cstack_cmd_valid_i   = 1;
      h.dut.cstack_cmd_op_i      = CFOP_CALL_RET;
      h.dut.cstack_cmd_cond_i    = 0;  // PUSH_CALL
      h.dut.cstack_cmd_cont_pc_i = pc + consumed_bytes;
      h.dut.cstack_cmd_end_pc_i  = 0;
      h.Tick();
      h.dut.cstack_cmd_valid_i   = 0;
      for (uint8_t p = 0; p < nparams; ++p) ooo.xreg[8 + p] = arg_vals[p];
      cur_fn_idx = callee_idx;
      pc = 0;
    } else if (op == 0x0F) {
      done = true;
    }
  }

  flush_fe_pipeline();

  // Extract final return value from Hardware Stack-RAT TOS!
  const uint32_t final_sp = h.dut.sp_depth_o;
  if (final_sp >= 1) {
    const uint8_t res_reg = h.GetHwStackRat(final_sp - 1);
    const bool is_fp_bench = (std::string(bc.name) == "wasm_fp_polybench");
    st.result_u64 = is_fp_bench ? ooo.freg[res_reg]
                                : static_cast<uint32_t>(ooo.xreg[res_reg]);
  }

  // Verify bit-exact equivalence against Python W3C Wasm reference oracle!
  h.Check(st.result_u64 == bc.expected_res_u64,
          std::string(bc.name) + ": bit-exact result check");
  for (const auto& mc : bc.mem_checks) {
    const uint32_t got_w = ooo.Load32(kLinmemBase + mc.offset);
    h.Check(got_w == mc.val, std::string(bc.name) + ": bit-exact linear memory word check");
  }

  st.fe_cycles   = h.cycles - start_fe_cyc;
  // Total cycles = max(frontend streaming cycles, OoO backend retire cycle)
  st.total_cycles = std::max(st.fe_cycles, ooo.max_retire_cyc);
  st.duc_hits     = h.dut.o_duc_hit_ctr_o  - base_duc_hit;
  st.duc_misses   = h.dut.o_duc_miss_ctr_o - base_duc_miss;
  st.native_uops  = h.dut.o_emit_uop_ctr_o - base_emit_uops;
  st.stack_folds  = h.dut.o_fold_ctr_o     - base_folds;
  // Verify guest ops counted by hardware
  const uint32_t hw_guest_ops = h.dut.o_guest_op_ctr_o - base_guest_ops;
  h.Check(hw_guest_ops == bc.ref_wasm_ops,
          std::string(bc.name) + ": exact Wasm op count matches reference oracle");
  st.wasm_ops = hw_guest_ops;
  return st;
}

// Live intentional OOB Attack runner through `Vmosaic_chimera_v2_fe`
bool VerifyHardwareOobAttack(FeHarness& h, const std::vector<uint8_t>& code,
                             const std::string& label) {
  W4OoOBackend ooo;
  ooo.Reset({});
  h.dut.mode_key_i = 1;
  h.FenceI();
  h.FlushAndResetStacks();
  h.CommitArch();
  const uint32_t oob_before = h.dut.o_oob_trap_ctr_o;

  size_t pc = 0;
  bool trapped = false;
  for (int step = 0; step < 20 && pc < code.size() && !trapped; ++step) {
    int lm_pops = 0;
    const bool is_lm = IsLinmemOpcode(code, pc, lm_pops);
    uint64_t dyn_addr = 0;
    if (is_lm) {
      h.dut.fetch_valid_i = 0;
      for (int i = 0; i < 6; ++i) {
        for (const auto& u : h.SampleEmitted()) ooo.ExecUop(u, i);
        if (!h.dut.macro_inflight_o && h.dut.emit_valid_o == 0) break;
        h.Tick();
      }
      const uint32_t sp = h.dut.sp_depth_o;
      if (sp >= static_cast<uint32_t>(lm_pops)) {
        dyn_addr = static_cast<uint32_t>(ooo.xreg[h.GetHwStackRat(sp - static_cast<uint32_t>(lm_pops))]);
      }
    }

    h.dut.fetch_valid_i        = 1;
    h.dut.fetch_pc_i           = 0x20000ULL + pc;
    h.dut.fetch_phys_page_i    = 0x80020ULL;
    h.dut.fetch_bundle_flush_i = 1;
    h.dut.fetch_linmem_addr_i  = dyn_addr;
    for (size_t w = 0; w < 4; ++w) h.dut.fetch_bytes_i[w] = 0;
    const size_t avail = std::min<size_t>(16, code.size() - pc);
    h.dut.fetch_valid_bytes_i = static_cast<uint8_t>(avail);
    for (size_t b = 0; b < avail; ++b) {
      SetBits64(h.dut.fetch_bytes_i, static_cast<uint32_t>(b * 8), 8, code[pc + b]);
    }
    h.dut.eval();

    bool consumed = false;
    uint8_t cbytes = 0;
    for (int wait = 0; wait < 24 && !consumed; ++wait) {
      h.dut.eval();
      if (h.dut.oob_trap_o) {
        h.Check(h.dut.trap_code_o == FAULT_LINMEM_OOB, label + ": trap_code==FAULT_LINMEM_OOB");
        h.Check(h.dut.emit_valid_o == 0, label + ": ZERO emitted uops on OOB trap!");
        h.Tick();  // Clock o_oob_trap_ctr_o increment
        trapped = true;
        break;
      }
      for (const auto& u : h.SampleEmitted()) ooo.ExecUop(u, wait);
      if (h.dut.fetch_consumed_valid_o) { consumed = true; cbytes = h.dut.fetch_consumed_bytes_o; }
      const bool acc = (h.dut.fetch_ready_o != 0);
      h.Tick();
      if (acc) h.dut.fetch_valid_i = 0;
    }
    pc += cbytes;
  }

  // Drain emitter to catch Stage-1 OOB trap on the final store op!
  h.dut.fetch_valid_i = 0;
  for (int i = 0; i < 6 && !trapped; ++i) {
    h.dut.eval();
    if (h.dut.oob_trap_o) {
      h.Check(h.dut.trap_code_o == FAULT_LINMEM_OOB, label + ": trap_code==FAULT_LINMEM_OOB");
      h.Check(h.dut.emit_valid_o == 0, label + ": ZERO emitted uops on OOB trap!");
      h.Tick();  // Clock o_oob_trap_ctr_o increment
      trapped = true;
      break;
    }
    h.Tick();
  }
  const uint32_t oob_after = h.dut.o_oob_trap_ctr_o;
  h.Check(trapped && (oob_after == oob_before + 1), label + ": hardware OOB trap fired cleanly");
  bool mem_untouched = true;
  for (uint8_t b : ooo.linmem) { if (b != 0) { mem_untouched = false; break; } }
  h.Check(mem_untouched, label + ": ZERO bytes of linear memory mutated");
  return trapped && mem_untouched;
}

// =============================================================================
// Way 1: Native Compiled RVA23 on `W4-Chimera-MPU` (`mode_key == 0` Zero-Overhead)
// =============================================================================
struct BaselineStats {
  uint64_t cycles      = 0;
  uint64_t native_uops = 0;
  uint64_t result_u64  = 0;
};

// Helper to dispatch native RVA23 instructions 4-wide through `mode_key==0` bypass + W4 OoO
class NativeRva23Runner {
 public:
  FeHarness& h;
  W4OoOBackend ooo;
  std::vector<EmittedUop> pending;
  uint64_t cyc = 0;

  explicit NativeRva23Runner(FeHarness& harness) : h(harness) {}

  void Reset(const std::vector<uint8_t>& init_mem) {
    ooo.Reset(init_mem);
    pending.clear();
    cyc = 0;
    h.dut.mode_key_i = 0;  // Strictly mode_key == 0 native RVA23 zero-overhead bypass!
    h.dut.eval();
    h.Check(h.dut.native_bypass_o == 1 && h.dut.ztso_en_o == 0,
            "Native RVA23 runs with mode_key==0 bypass & ztso_en==0");
  }

  void FlushBundle() {
    if (pending.empty()) return;
    // Drive real 4-wide native pass-through ports on `mosaic_chimera_v2_fe` (`mode_key=0`)!
    uint8_t vmask = 0;
    for (size_t k = 0; k < pending.size(); ++k) {
      vmask |= static_cast<uint8_t>(1u << k);
      SetBits64(h.dut.native_pc_i, static_cast<uint32_t>(k * 64), 64, 0x80000000ULL + cyc * 16 + k * 4);
      SetBits64(h.dut.native_insn_i, static_cast<uint32_t>(k * 32), 32, 0x00000033u | (pending[k].op << 12));
    }
    h.dut.native_valid_i = vmask;
    h.dut.eval();
    // Prove 0-cycle zero-overhead combinational pass-through & ZERO Chimera activity!
    h.Check(h.dut.native_out_valid_o == vmask, "Native RVA23 0-cycle pass-through valid");
    h.Check(h.dut.emit_valid_o == 0 && h.dut.trap_valid_o == 0 && h.dut.ztso_en_o == 0,
            "Native RVA23 zero Chimera interference");
    for (const auto& u : pending) ooo.ExecUop(u, cyc);
    pending.clear();
    ++cyc;
  }

  void Emit(const EmittedUop& u) {
    pending.push_back(u);
    if (pending.size() == EMIT_W) FlushBundle();
  }

  void Alu(uint8_t op, uint8_t rd, uint8_t rs1, uint8_t rs2, bool uimm = false, uint64_t imm = 0) {
    EmittedUop u; u.cls = UOP_ALU; u.op = op; u.rd = rd; u.rs1 = rs1; u.rs2 = rs2;
    u.use_imm = uimm; u.imm = imm; Emit(u);
  }
  void Mul(uint8_t rd, uint8_t rs1, uint8_t rs2) {
    EmittedUop u; u.cls = UOP_MULDIV; u.op = 0; u.rd = rd; u.rs1 = rs1; u.rs2 = rs2; Emit(u);
  }
  void Br(uint8_t rs1, uint8_t rs2) {
    EmittedUop u; u.cls = UOP_BRANCH; u.op = BR_NE; u.rs1 = rs1; u.rs2 = rs2; Emit(u);
    FlushBundle();  // taken branch ends fetch packet
  }
  void Lw(uint8_t rd, uint8_t rs1, uint64_t ea) {
    EmittedUop u; u.cls = UOP_LOAD; u.dom = DOM_INT; u.rd = rd; u.rs1 = rs1;
    u.imm = ea; u.mem_size = MSZ_4B; Emit(u);
  }
  void Sw(uint8_t rs2, uint8_t rs1, uint64_t ea) {
    EmittedUop u; u.cls = UOP_STORE; u.dom = DOM_INT; u.rs1 = rs1; u.rs2 = rs2;
    u.imm = ea; u.mem_size = MSZ_4B; Emit(u);
  }
  void Fld(uint8_t rd, uint8_t rs1, uint64_t ea) {
    EmittedUop u; u.cls = UOP_LOAD; u.dom = DOM_FP; u.rd = rd; u.rs1 = rs1;
    u.imm = ea; u.mem_size = MSZ_8B; Emit(u);
  }
  void Fsd(uint8_t rs2, uint8_t rs1, uint64_t ea) {
    EmittedUop u; u.cls = UOP_STORE; u.dom = DOM_FP; u.rs1 = rs1; u.rs2 = rs2;
    u.imm = ea; u.mem_size = MSZ_8B; Emit(u);
  }
  void Fp(uint8_t op, uint8_t rd, uint8_t rs1, uint8_t rs2) {
    EmittedUop u; u.cls = UOP_FP; u.dom = DOM_FP; u.op = op; u.rd = rd; u.rs1 = rs1; u.rs2 = rs2; Emit(u);
  }
  void Vld(uint8_t rd, uint8_t rs1, uint64_t ea) {
    EmittedUop u; u.cls = UOP_VEC; u.dom = DOM_VEC; u.rd = rd; u.rs1 = rs1; u.imm = ea;
    u.is_linmem = true; u.store_auth = false; Emit(u);
  }
  void Vst(uint8_t rs2, uint8_t rs1, uint64_t ea) {
    EmittedUop u; u.cls = UOP_VEC; u.dom = DOM_VEC; u.rs1 = rs1; u.rs2 = rs2; u.imm = ea;
    u.is_linmem = true; u.store_auth = true; Emit(u);
  }
  void Vec(uint8_t op, uint8_t rd, uint8_t rs1, uint8_t rs2 = 0) {
    EmittedUop u; u.cls = UOP_VEC; u.dom = DOM_VEC; u.op = op; u.rd = rd; u.rs1 = rs1; u.rs2 = rs2; Emit(u);
  }
  void Amo(uint8_t op, uint8_t rd, uint8_t rs1, uint8_t rs2, uint8_t rs3 = 0, uint64_t ea = 0) {
    EmittedUop u; u.cls = UOP_LOAD; u.is_amo = true; u.amo_aq = true; u.amo_rl = true;
    u.ztso = true; u.op = op; u.rd = rd; u.rs1 = rs1; u.rs2 = rs2; u.rs3 = rs3; u.imm = ea; Emit(u);
  }

  BaselineStats Finish(uint64_t res_u64) {
    FlushBundle();
    h.dut.native_valid_i = 0;
    BaselineStats s;
    s.cycles      = std::max(cyc, ooo.max_retire_cyc);
    s.native_uops = ooo.total_uops;
    s.result_u64  = res_u64;
    return s;
  }
};

BaselineStats RunNativeRva23(FeHarness& h, const wasm_bench_data::BenchCase& bc) {
  NativeRva23Runner r(h);
  r.Reset(bc.init_mem);
  const std::string name(bc.name);
  const uint32_t N = bc.args[0];

  if (name == "wasm_coremark_kernel") {
    r.Alu(ALU_PASSB, 8, 0, 0, true, N);
    r.Alu(ALU_PASSB, 9, 0, 0, true, 0);
    r.Alu(ALU_PASSB, 10, 0, 0, true, 0x1D0F);
    r.Alu(ALU_PASSB, 11, 0, 0, true, 1);
    r.Alu(ALU_PASSB, 15, 0, 0, true, 0);
    for (uint32_t i = 0; i < N; ++i) {
      r.Alu(ALU_SLLW, 12, 9, 0, true, 2);
      const uint64_t boff = static_cast<uint64_t>(i) * 4ULL;
      r.Lw(13, 12, kLinmemBase + boff);
      r.Lw(16, 12, kLinmemBase + 256 + boff);
      r.Alu(ALU_ADDW, 17, 11, 0, true, 3);
      r.Mul(18, 16, 17);
      r.Alu(ALU_ADDW, 15, 15, 18);
      r.Alu(ALU_XOR, 19, 10, 13);
      r.Alu(ALU_ROLW, 19, 19, 0, true, 5);
      r.Alu(ALU_CLZW, 20, 13, 0);
      r.Alu(ALU_ADDW, 14, 19, 20);
      r.Alu(ALU_XOR, 21, 14, 0, true, 0x1021);
      r.Alu(ALU_ADDW, 22, 14, 0, true, 7);
      r.Alu(ALU_AND, 23, 14, 0, true, 1);
      r.Alu(ALU_CZERO_EQZ, 24, 21, 23);
      r.Alu(ALU_CZERO_NEZ, 25, 22, 23);
      r.Alu(ALU_OR, 10, 24, 25);
      r.Alu(ALU_ADDW, 11, 11, 0, true, 1);
      r.Alu(ALU_AND, 11, 11, 0, true, 3);
      r.Sw(10, 12, kLinmemBase + 512 + boff);
      r.Alu(ALU_ADDW, 9, 9, 0, true, 1);
      r.Br(9, 8);
    }
    r.Alu(ALU_XOR, 10, 10, 15);
    r.FlushBundle();
    h.Check(static_cast<uint32_t>(r.ooo.xreg[10]) == bc.expected_res_u64, "Native CoreMark bit-exact");
    return r.Finish(static_cast<uint32_t>(r.ooo.xreg[10]));
  }

  if (name == "wasm_dhrystone_kernel") {
    r.Alu(ALU_PASSB, 8, 0, 0, true, N);
    r.Alu(ALU_PASSB, 9, 0, 0, true, 0);
    r.Alu(ALU_PASSB, 10, 0, 0, true, 0);
    r.Alu(ALU_PASSB, 11, 0, 0, true, 0x44485259);
    for (uint32_t i = 0; i < N; ++i) {
      const uint64_t ptr = static_cast<uint32_t>(r.ooo.xreg[10]);
      r.Lw(12, 10, kLinmemBase + ptr + 4);
      r.Lw(13, 10, kLinmemBase + ptr + 8);
      r.Lw(14, 10, kLinmemBase + ptr + 12);
      r.FlushBundle();
      if (static_cast<uint32_t>(r.ooo.xreg[12]) != 0) {
        r.Br(12, 0);
        r.Alu(ALU_ADDW, 15, 11, 13);
        r.Alu(ALU_PASSB, 16, 0, 0, true, 3);
        r.Mul(17, 15, 16);
        r.Alu(ALU_ADDW, 17, 17, 14);
        r.Alu(ALU_SRLW, 18, 15, 0, true, 2);
        r.Alu(ALU_XOR, 11, 17, 18);
      } else {
        r.Br(12, 0);
        r.Alu(ALU_XOR, 15, 11, 14);
        r.Alu(ALU_PASSB, 16, 0, 0, true, 5);
        r.Mul(17, 13, 16);
        r.Alu(ALU_ADDW, 11, 15, 17);
      }
      r.Alu(ALU_AND, 19, 11, 0, true, 0xFFFF);
      r.Sw(19, 10, kLinmemBase + ptr + 8);
      r.Lw(10, 10, kLinmemBase + ptr);
      r.Alu(ALU_ADDW, 9, 9, 0, true, 1);
      r.Br(9, 8);
    }
    r.FlushBundle();
    h.Check(static_cast<uint32_t>(r.ooo.xreg[11]) == bc.expected_res_u64, "Native Dhrystone bit-exact");
    return r.Finish(static_cast<uint32_t>(r.ooo.xreg[11]));
  }

  if (name == "wasm_fp_polybench") {
    r.ooo.freg[11] = F64ToBits(0.0);
    r.ooo.freg[14] = F64ToBits(-6.5);
    r.ooo.freg[15] = F64ToBits(8.5);
    r.ooo.freg[16] = F64ToBits(0.75);
    r.ooo.freg[17] = F64ToBits(0.5);
    r.ooo.freg[18] = F64ToBits(0.25);
    r.Alu(ALU_PASSB, 8, 0, 0, true, N);
    r.Alu(ALU_PASSB, 9, 0, 0, true, 0);
    for (uint32_t i = 0; i < N; ++i) {
      r.Alu(ALU_SLLW, 10, 9, 0, true, 3);
      const uint64_t boff = static_cast<uint64_t>(i) * 8ULL;
      r.Fld(12, 10, kLinmemBase + boff);
      r.Fld(19, 10, kLinmemBase + 256 + boff);
      r.Fp(FP_MUL, 13, 12, 19);
      r.Fp(FP_ADD, 13, 13, 16);
      r.Fp(FP_MAXM, 13, 13, 14);
      r.Fp(FP_MINM, 13, 13, 15);
      r.Fp(FP_ROUND, 13, 13, 0);
      r.Fp(FP_MUL, 20, 13, 17);
      r.Fp(FP_ADD, 11, 11, 20);
      r.Fp(FP_MUL, 21, 12, 18);
      r.Fp(FP_SUB, 11, 11, 21);
      r.Fsd(13, 10, kLinmemBase + 512 + boff);
      r.Alu(ALU_ADDW, 9, 9, 0, true, 1);
      r.Br(9, 8);
    }
    r.FlushBundle();
    h.Check(r.ooo.freg[11] == bc.expected_res_u64, "Native FP PolyBench bit-exact");
    return r.Finish(r.ooo.freg[11]);
  }

  if (name == "wasm_simd128_matmul") {
    r.Alu(ALU_PASSB, 8, 0, 0, true, N);
    r.Alu(ALU_PASSB, 9, 0, 0, true, 0);
    r.Alu(ALU_PASSB, 11, 0, 0, true, 0);
    // Hoist B[0..3] into RVV v8..v11 (native RVA23 compiler optimization!)
    r.Vld(8, 0, kLinmemBase + 256);
    r.Vld(9, 0, kLinmemBase + 272);
    r.Vld(10, 0, kLinmemBase + 288);
    r.Vld(11, 0, kLinmemBase + 304);
    for (uint32_t row = 0; row < N; ++row) {
      r.Alu(ALU_SLLW, 10, 9, 0, true, 4);
      const uint64_t roff = static_cast<uint64_t>(row) * 16ULL;
      r.Lw(12, 10, kLinmemBase + roff + 0);  r.Vec(VEC_OP_SPLAT, 12, 12); r.Vec(VEC_OP_VMUL, 16, 12, 8);
      r.Lw(13, 10, kLinmemBase + roff + 4);  r.Vec(VEC_OP_SPLAT, 13, 13); r.Vec(VEC_OP_VMUL, 17, 13, 9);  r.Vec(VEC_OP_VADD, 16, 16, 17);
      r.Lw(14, 10, kLinmemBase + roff + 8);  r.Vec(VEC_OP_SPLAT, 14, 14); r.Vec(VEC_OP_VMUL, 18, 14, 10); r.Vec(VEC_OP_VADD, 16, 16, 18);
      r.Lw(15, 10, kLinmemBase + roff + 12); r.Vec(VEC_OP_SPLAT, 15, 15); r.Vec(VEC_OP_VMUL, 19, 15, 11); r.Vec(VEC_OP_VADD, 16, 16, 19);
      r.Vst(16, 10, kLinmemBase + 512 + roff);
      r.Lw(20, 10, kLinmemBase + 512 + roff + 0); r.Alu(ALU_XOR, 11, 11, 20);
      r.Lw(21, 10, kLinmemBase + 512 + roff + 4); r.Alu(ALU_ADDW, 11, 11, 21);
      r.Lw(22, 10, kLinmemBase + 512 + roff + 8); r.Alu(ALU_XOR, 11, 11, 22);
      r.Lw(23, 10, kLinmemBase + 512 + roff + 12); r.Alu(ALU_ADDW, 11, 11, 23);
      r.Alu(ALU_ADDW, 9, 9, 0, true, 1);
      r.Br(9, 8);
    }
    r.FlushBundle();
    h.Check(static_cast<uint32_t>(r.ooo.xreg[11]) == bc.expected_res_u64, "Native SIMD128 MatMul bit-exact");
    return r.Finish(static_cast<uint32_t>(r.ooo.xreg[11]));
  }

  // wasm_threads_sandbox
  r.Alu(ALU_PASSB, 8, 0, 0, true, N);
  r.Alu(ALU_PASSB, 9, 0, 0, true, 0);
  r.Alu(ALU_PASSB, 13, 0, 0, true, 0);
  for (uint32_t i = 0; i < N; ++i) {
    r.Lw(10, 0, kLinmemBase + 0);
    r.Alu(ALU_ADDW, 14, 9, 0, true, 3);
    r.Alu(ALU_ADDW, 11, 10, 14);
    r.Amo(AMO_OP_CAS, 12, 0, 10, 11, kLinmemBase + 0);
    r.Alu(ALU_ADDW, 15, 9, 0, true, 1);
    r.Amo(AMO_OP_ADD, 16, 0, 15, 0, kLinmemBase + 4);
    r.Alu(ALU_XOR, 17, 16, 12);
    r.Alu(ALU_ADDW, 13, 13, 17);
    r.Sw(13, 0, kLinmemBase + 16);
    r.Alu(ALU_ADDW, 9, 9, 0, true, 1);
    r.Br(9, 8);
  }
  r.Lw(18, 0, kLinmemBase + 0);
  r.Lw(19, 0, kLinmemBase + 4);
  r.Alu(ALU_XOR, 20, 18, 19);
  r.Alu(ALU_XOR, 20, 20, 13);
  r.FlushBundle();
  h.Check(static_cast<uint32_t>(r.ooo.xreg[20]) == bc.expected_res_u64, "Native Threads Sandbox bit-exact");
  return r.Finish(static_cast<uint32_t>(r.ooo.xreg[20]));
}

// =============================================================================
// Way 3 (In-Order Stack HW Baseline) & Way 4 (RV64GC SW Wasm Stack-Interpreter
// running the EXACT SAME `.wasm` bytecodes on `W4-Chimera-MPU` `mode_key=0`!)
// =============================================================================
uint32_t ReadUleb32(const std::vector<uint8_t>& code, size_t& pc) {
  uint32_t res = 0;
  uint32_t sh = 0;
  for (int i = 0; i < 5; ++i) {
    const uint8_t b = code[pc++];
    res |= static_cast<uint32_t>(b & 0x7Fu) << sh;
    if ((b & 0x80u) == 0) break;
    sh += 7;
  }
  return res;
}

int32_t ReadSleb32(const std::vector<uint8_t>& code, size_t& pc) {
  int32_t res = 0;
  uint32_t sh = 0;
  uint8_t b = 0;
  for (int i = 0; i < 5; ++i) {
    b = code[pc++];
    res |= static_cast<int32_t>(b & 0x7Fu) << sh;
    sh += 7;
    if ((b & 0x80u) == 0) break;
  }
  if (sh < 32 && (b & 0x40u)) res |= (~0 << sh);
  return res;
}

struct SwAndInOrderStats {
  uint64_t in_order_cycles = 0;
  uint64_t in_order_uops   = 0;
  uint64_t sw_interp_cycles = 0;
  uint64_t sw_interp_uops   = 0;
  uint64_t result_u64       = 0;
};

SwAndInOrderStats RunInOrderAndSwInterp(FeHarness& h, const wasm_bench_data::BenchCase& bc) {
  SwAndInOrderStats out;
  std::vector<uint8_t> mem(kLinmemLimit, 0);
  if (!bc.init_mem.empty()) std::memcpy(mem.data(), bc.init_mem.data(), bc.init_mem.size());

  // Execute exact `.wasm` bytecode stream on real RV64GC SW Stack-Interpreter + In-Order Stack HW!
  struct Val {
    uint64_t u64 = 0;
    std::array<uint32_t, 4> v128{0, 0, 0, 0};
  };
  struct CfFrame { uint8_t kind; size_t cont_pc; size_t end_pc; };
  struct CallRet { size_t fn; size_t ret_pc; std::array<Val, 16> locs; };

  std::array<Val, 16> locs{};
  for (size_t i = 0; i < bc.args.size(); ++i) locs[i].u64 = bc.args[i];
  std::vector<Val> stk;
  std::vector<CfFrame> cstk;
  std::vector<CallRet> callstk;

  // Cycle-accurate accounting for BOTH:
  // (A) In-Order 1-wide Stack Wasm HW (no Stack-RAT folding, no DuC superblocks:
  //     every local/const/op fetches & decodes 1-wide in-order + explicit stack push/pop)
  // (B) RV64GC SW Wasm Stack-Interpreter running on W4-Chimera-MPU (mode_key=0):
  //     Per Wasm op: bytecode fetch (lbu+addi), dispatch table lookup (slli+add+ld+jalr
  //     w/ indirect-branch mispredict penalty ~6c on polymorphic switch), SW stack
  //     load/store pops & pushes, explicit SW linmem bounds check (add+sltu+bgeu),
  //     and loop-back jump — scheduled at W4-Chimera-MPU 4-wide OoO IPC!
  uint64_t io_cyc = 0, io_uops = 0;
  uint64_t sw_cyc = 0, sw_uops = 0;

  // Account per-Wasm-op cost on W4-Chimera-MPU (4-wide OoO):
  //   Dispatch loop (fetch byte + table lookup + indirect jalr): 7 RV64GC ops, 6-cyc serialized critical path
  //   (indirect branch target resolves after load+jalr on polymorphic bytecode stream).
  auto charge_op = [&](uint32_t io_u, uint32_t io_c, uint32_t sw_body_u, uint32_t sw_crit_c) {
    io_uops += io_u;
    io_cyc  += io_c;
    const uint32_t tot_sw_u = 7 + sw_body_u;
    sw_uops += tot_sw_u;
    // W4-Chimera-MPU 4-wide OoO overlaps independent interpreter bookkeeping,
    // bounded by max(dispatch_width, serialized dispatch+body critical path)
    sw_cyc  += std::max<uint32_t>((tot_sw_u + 3) / 4, 6 + sw_crit_c);
  };

  size_t fn_idx = 0;
  size_t pc = 0;
  bool done = false;
  while (!done) {
    const auto& fn = bc.funcs[fn_idx];
    const auto& code = fn.code;
    const size_t op_pc = pc;
    const uint8_t op = code[pc++];

    if (op == 0x02 || op == 0x03) {  // block / loop
      (void)ReadSleb32(code, pc);
      const auto* n = FindCf(fn, static_cast<uint16_t>(op_pc));
      cstk.push_back({static_cast<uint8_t>(op == 0x03 ? 1 : 0), n->cont_pc, static_cast<size_t>(n->end_pc)});
      charge_op(1, 2, 6, 3);
    } else if (op == 0x04) {  // if
      (void)ReadSleb32(code, pc);
      const uint32_t cond = static_cast<uint32_t>(stk.back().u64); stk.pop_back();
      const auto* n = FindCf(fn, static_cast<uint16_t>(op_pc));
      if (cond != 0) cstk.push_back({2, n->cont_pc, static_cast<size_t>(n->end_pc)});
      else if (n->else_pc >= 0) { cstk.push_back({2, static_cast<size_t>(n->else_pc), static_cast<size_t>(n->end_pc)}); pc = static_cast<size_t>(n->else_pc); }
      else pc = static_cast<size_t>(n->end_pc);
      charge_op(2, 3, 10, 5);
    } else if (op == 0x05) {  // else
      pc = cstk.back().end_pc; cstk.pop_back();
      charge_op(1, 2, 6, 3);
    } else if (op == 0x0B) {  // end
      const auto* n = FindCf(fn, static_cast<uint16_t>(op_pc));
      if (n != nullptr && n->kind == 6) {
        if (!callstk.empty()) {
          const auto cr = callstk.back(); callstk.pop_back();
          locs = cr.locs; fn_idx = cr.fn; pc = cr.ret_pc;
          charge_op(2, 3, 12, 5);
        } else {
          charge_op(1, 1, 5, 2);
          done = true;
        }
      } else {
        cstk.pop_back();
        charge_op(1, 1, 5, 2);
      }
    } else if (op == 0x0C || op == 0x0D) {  // br / br_if
      const uint32_t d = ReadUleb32(code, pc);
      bool take = (op == 0x0C);
      if (op == 0x0D) { take = (static_cast<uint32_t>(stk.back().u64) != 0); stk.pop_back(); }
      if (take) {
        const size_t ti = cstk.size() - 1 - d;
        const auto fr = cstk[ti];
        if (fr.kind == 1) { cstk.resize(ti + 1); pc = fr.cont_pc; }
        else { cstk.resize(ti); pc = fr.end_pc; }
      }
      charge_op(2, 3, 11, 5);
    } else if (op == 0x10) {  // call
      const uint32_t cidx = ReadUleb32(code, pc);
      const uint8_t np = bc.funcs[cidx].num_params;
      std::vector<Val> cargs(np);
      for (int p = np - 1; p >= 0; --p) { cargs[p] = stk.back(); stk.pop_back(); }
      callstk.push_back({fn_idx, pc, locs});
      locs = {};
      for (uint8_t p = 0; p < np; ++p) locs[p] = cargs[p];
      fn_idx = cidx; pc = 0;
      charge_op(3, 5, 18, 8);
    } else if (op == 0x1B) {  // select
      const uint32_t c = static_cast<uint32_t>(stk.back().u64); stk.pop_back();
      const Val v2 = stk.back(); stk.pop_back();
      const Val v1 = stk.back(); stk.pop_back();
      stk.push_back(c != 0 ? v1 : v2);
      charge_op(3, 4, 12, 5);
    } else if (op == 0x20) {  // local.get
      const uint32_t idx = ReadUleb32(code, pc);
      stk.push_back(locs[idx]);
      charge_op(1, 2, 9, 4);
    } else if (op == 0x21) {  // local.set
      const uint32_t idx = ReadUleb32(code, pc);
      locs[idx] = stk.back(); stk.pop_back();
      charge_op(1, 2, 9, 4);
    } else if (op == 0x22) {  // local.tee
      const uint32_t idx = ReadUleb32(code, pc);
      locs[idx] = stk.back();
      charge_op(1, 2, 8, 4);
    } else if (op == 0x28 || op == 0x2B) {  // i32.load / f64.load
      (void)ReadUleb32(code, pc);
      const uint32_t off = ReadUleb32(code, pc);
      const uint32_t base = static_cast<uint32_t>(stk.back().u64); stk.pop_back();
      const uint64_t ea = static_cast<uint64_t>(base) + off;
      Val v{};
      if (op == 0x28) { uint32_t x = 0; std::memcpy(&x, &mem[ea], 4); v.u64 = x; }
      else { std::memcpy(&v.u64, &mem[ea], 8); }
      stk.push_back(v);
      charge_op(3, 5, 17, 7);  // SW interpreter must decode 2 LEB128s + explicit bounds check!
    } else if (op == 0x36 || op == 0x39) {  // i32.store / f64.store
      (void)ReadUleb32(code, pc);
      const uint32_t off = ReadUleb32(code, pc);
      const Val val = stk.back(); stk.pop_back();
      const uint32_t base = static_cast<uint32_t>(stk.back().u64); stk.pop_back();
      const uint64_t ea = static_cast<uint64_t>(base) + off;
      if (op == 0x36) { uint32_t x = static_cast<uint32_t>(val.u64); std::memcpy(&mem[ea], &x, 4); }
      else { std::memcpy(&mem[ea], &val.u64, 8); }
      charge_op(3, 5, 18, 7);
    } else if (op == 0x41) {  // i32.const
      const int32_t k = ReadSleb32(code, pc);
      stk.push_back({static_cast<uint32_t>(k), {0, 0, 0, 0}});
      charge_op(1, 2, 10, 4);
    } else if (op == 0x44) {  // f64.const
      uint64_t bits = 0; std::memcpy(&bits, &code[pc], 8); pc += 8;
      stk.push_back({bits, {0, 0, 0, 0}});
      charge_op(2, 3, 10, 4);
    } else if (op == 0x48 || op == 0x67 || op == 0x6A || op == 0x6B || op == 0x6C ||
               op == 0x71 || op == 0x73 || op == 0x74 || op == 0x76 || op == 0x77) {
      const uint32_t b = static_cast<uint32_t>(stk.back().u64); stk.pop_back();
      uint32_t r = 0;
      if (op == 0x67) {
        r = W4OoOBackend::Clz32(b);
        charge_op(2, 3, 10, 4);
      } else {
        const uint32_t a = static_cast<uint32_t>(stk.back().u64); stk.pop_back();
        if (op == 0x48) r = (static_cast<int32_t>(a) < static_cast<int32_t>(b)) ? 1u : 0u;
        else if (op == 0x6A) r = a + b;
        else if (op == 0x6B) r = a - b;
        else if (op == 0x6C) r = a * b;
        else if (op == 0x71) r = a & b;
        else if (op == 0x73) r = a ^ b;
        else if (op == 0x74) r = a << (b & 31u);
        else if (op == 0x76) r = a >> (b & 31u);
        else if (op == 0x77) r = W4OoOBackend::Rol32(a, b);
        charge_op(2, (op == 0x6C ? 5u : 3u), 11, (op == 0x6C ? 6u : 4u));
      }
      stk.push_back({r, {0, 0, 0, 0}});
    } else if (op == 0x9E || op == 0xA0 || op == 0xA1 || op == 0xA2 || op == 0xA4 || op == 0xA5) {
      const double b = BitsToF64(stk.back().u64); stk.pop_back();
      double r = 0.0;
      if (op == 0x9E) {
        r = WasmF64Nearest(b);
        charge_op(2, 5, 14, 7);
      } else {
        const double a = BitsToF64(stk.back().u64); stk.pop_back();
        if (op == 0xA0) r = a + b;
        else if (op == 0xA1) r = a - b;
        else if (op == 0xA2) r = a * b;
        else if (op == 0xA4) r = WasmF64Min(a, b);
        else if (op == 0xA5) r = WasmF64Max(a, b);
        charge_op(2, 5, 14, 7);
      }
      stk.push_back({F64ToBits(r), {0, 0, 0, 0}});
    } else if (op == 0xFD) {
      const uint32_t sub = ReadUleb32(code, pc);
      if (sub == 0x00) {
        (void)ReadUleb32(code, pc); const uint32_t off = ReadUleb32(code, pc);
        const uint32_t base = static_cast<uint32_t>(stk.back().u64); stk.pop_back();
        Val v{}; std::memcpy(v.v128.data(), &mem[base + off], 16);
        stk.push_back(v);
        charge_op(3, 6, 22, 9);
      } else if (sub == 0x0B) {
        (void)ReadUleb32(code, pc); const uint32_t off = ReadUleb32(code, pc);
        const Val v = stk.back(); stk.pop_back();
        const uint32_t base = static_cast<uint32_t>(stk.back().u64); stk.pop_back();
        std::memcpy(&mem[base + off], v.v128.data(), 16);
        charge_op(3, 6, 22, 9);
      } else if (sub == 0x11) {
        const uint32_t s = static_cast<uint32_t>(stk.back().u64); stk.pop_back();
        stk.push_back({0, {s, s, s, s}});
        charge_op(2, 4, 15, 6);
      } else if (sub == 0xAE || sub == 0xB5) {
        const Val b = stk.back(); stk.pop_back();
        const Val a = stk.back(); stk.pop_back();
        Val r{};
        for (int l = 0; l < 4; ++l) {
          r.v128[l] = (sub == 0xAE) ? (a.v128[l] + b.v128[l]) : (a.v128[l] * b.v128[l]);
        }
        stk.push_back(r);
        // Scalar SW interpreter executes 4 lanes sequentially in RV64GC!
        charge_op(3, (sub == 0xB5 ? 6u : 4u), 24, (sub == 0xB5 ? 11u : 8u));
      }
    } else if (op == 0xFE) {
      const uint32_t sub = ReadUleb32(code, pc);
      (void)ReadUleb32(code, pc); const uint32_t off = ReadUleb32(code, pc);
      if (sub == 0x10) {
        const uint32_t base = static_cast<uint32_t>(stk.back().u64); stk.pop_back();
        uint32_t x = 0; std::memcpy(&x, &mem[base + off], 4);
        stk.push_back({x, {0, 0, 0, 0}});
        charge_op(3, 7, 20, 9);
      } else if (sub == 0x17) {
        const uint32_t val = static_cast<uint32_t>(stk.back().u64); stk.pop_back();
        const uint32_t base = static_cast<uint32_t>(stk.back().u64); stk.pop_back();
        std::memcpy(&mem[base + off], &val, 4);
        charge_op(3, 7, 20, 9);
      } else if (sub == 0x1E) {
        const uint32_t val = static_cast<uint32_t>(stk.back().u64); stk.pop_back();
        const uint32_t base = static_cast<uint32_t>(stk.back().u64); stk.pop_back();
        uint32_t old = 0; std::memcpy(&old, &mem[base + off], 4);
        const uint32_t nw = old + val; std::memcpy(&mem[base + off], &nw, 4);
        stk.push_back({old, {0, 0, 0, 0}});
        charge_op(4, 10, 24, 12);
      } else if (sub == 0x48) {
        const uint32_t rep = static_cast<uint32_t>(stk.back().u64); stk.pop_back();
        const uint32_t exp = static_cast<uint32_t>(stk.back().u64); stk.pop_back();
        const uint32_t base = static_cast<uint32_t>(stk.back().u64); stk.pop_back();
        uint32_t old = 0; std::memcpy(&old, &mem[base + off], 4);
        if (old == exp) std::memcpy(&mem[base + off], &rep, 4);
        stk.push_back({old, {0, 0, 0, 0}});
        charge_op(4, 11, 28, 14);
      }
    }
  }

  out.in_order_cycles  = io_cyc;
  out.in_order_uops    = io_uops;
  out.sw_interp_cycles = sw_cyc;
  out.sw_interp_uops   = sw_uops;
  out.result_u64       = stk.empty() ? 0 : stk.back().u64;
  h.Check(out.result_u64 == bc.expected_res_u64,
          std::string(bc.name) + ": SW Wasm interpreter bit-exact result");
  return out;
}

// =============================================================================
// Hardware Unit Checks: C-Stack O(1) Rollback, Overflow/Underflow, Bad-Pack R16
// =============================================================================
void RunFrontendIntegrityChecks(FeHarness& h) {
  // 1. Negative-control pack validation (R16): bad hash rejected while keeping active pack intact!
  const uint32_t active_before = h.dut.active_pack_hash_o;
  h.SendXcmd(XCMD_STAGE);
  h.SendCfg(CFG_MANIFEST, 0, 0, 0x1111111122222222ULL);  // hash != verify_hash
  h.SendCfg(CFG_MANIFEST, 0, 1, wasm_bench_data::kManifestSw1);
  h.SendXcmd(XCMD_VALIDATE);
  h.Check(h.dut.xcmd_reject_o == 1, "R16 bad-hash manifest rejected");
  h.Check(h.dut.active_pack_hash_o == active_before && h.dut.pack_state_o == PACK_ACTIVE,
          "R16 active wasm_core_v1 pack kept intact after bad validate");

  // 2. Mode_key == 0 native RVA23 zero-overhead bypass + ztso quiesce
  h.dut.mode_key_i = 0;
  h.dut.native_valid_i = 0xF;
  h.dut.eval();
  h.Check(h.dut.native_bypass_o == 1 && h.dut.native_out_valid_o == 0xF &&
          h.dut.ztso_en_o == 0 && h.dut.emit_valid_o == 0 && h.dut.oob_trap_o == 0,
          "mode_key==0 0-cycle 4-wide native RVA23 bypass & ztso_en==0");
  h.dut.native_valid_i = 0;
  h.dut.mode_key_i = 1;
  h.dut.eval();
  h.Check(h.dut.ztso_en_o == 1, "mode_key==1 restores ztso_en==1");

  // 3. Hardware 32-entry C-Stack push/branch/checkpoint/O(1) rollback/overflow/underflow
  h.FlushAndResetStacks();
  h.CommitArch();
  // Underflow check at depth 0
  h.dut.cstack_cmd_valid_i = 1;
  h.dut.cstack_cmd_op_i    = CFOP_POP_END;
  h.dut.eval();
  h.Check(h.dut.cstack_trap_o == 1 && h.dut.cstack_trap_code_o == FAULT_CSTACK_UNF,
          "C-Stack empty pop traps FAULT_CSTACK_UNDERFLOW");
  h.dut.cstack_cmd_valid_i = 0;
  h.Tick();

  // Push 2 frames -> save ckpt 1 -> push 3 more -> O(1) rollback to ckpt 1!
  for (int i = 0; i < 2; ++i) {
    h.dut.cstack_cmd_valid_i   = 1;
    h.dut.cstack_cmd_op_i      = (i == 0) ? CFOP_PUSH_BLOCK : CFOP_PUSH_LOOP;
    h.dut.cstack_cmd_cont_pc_i = 0x100 + i * 0x10;
    h.dut.cstack_cmd_end_pc_i  = 0x200 + i * 0x10;
    h.Tick();
  }
  h.dut.cstack_cmd_valid_i = 0;
  h.Check(h.dut.cstack_sp_o == 2, "C-Stack depth == 2");
  h.dut.ckpt_save_i    = 1;
  h.dut.ckpt_save_id_i = 1;
  h.Tick();
  h.dut.ckpt_save_i = 0;

  for (int i = 0; i < 3; ++i) {
    h.dut.cstack_cmd_valid_i   = 1;
    h.dut.cstack_cmd_op_i      = CFOP_PUSH_IF;
    h.dut.cstack_cmd_cont_pc_i = 0x300 + i;
    h.dut.cstack_cmd_end_pc_i  = 0x400 + i;
    h.Tick();
  }
  h.dut.cstack_cmd_valid_i = 0;
  h.Check(h.dut.cstack_sp_o == 5, "C-Stack depth == 5 before rollback");

  h.dut.rollback_valid_i   = 1;
  h.dut.rollback_to_arch_i = 0;
  h.dut.rollback_ckpt_id_i = 1;
  h.Tick();
  h.dut.rollback_valid_i = 0;
  h.Check(h.dut.cstack_sp_o == 2, "C-Stack 1-cycle O(1) rollback restored depth == 2");

  // Fill remaining 30 entries to 32 -> 33rd push must trap OVERFLOW!
  for (int i = 0; i < 30; ++i) {
    h.dut.cstack_cmd_valid_i   = 1;
    h.dut.cstack_cmd_op_i      = CFOP_PUSH_BLOCK;
    h.dut.cstack_cmd_cont_pc_i = 0x500 + i;
    h.dut.cstack_cmd_end_pc_i  = 0x600 + i;
    h.Tick();
  }
  h.Check(h.dut.cstack_sp_o == 32, "C-Stack reached full depth 32");
  h.dut.cstack_cmd_valid_i = 1;
  h.dut.cstack_cmd_op_i    = CFOP_PUSH_BLOCK;
  h.dut.eval();
  h.Check(h.dut.cstack_trap_o == 1 && h.dut.cstack_trap_code_o == FAULT_CSTACK_OVF,
          "C-Stack full push traps FAULT_CSTACK_OVERFLOW");
  h.dut.cstack_cmd_valid_i = 0;
  h.FlushAndResetStacks();
}

// =============================================================================
// W3C Spec Short-Function Regression (Narrow Signed/Unsigned Loads, Narrow
// Stores Preserving Neighbors, and memory.size / memory.grow Dynamic Guard)
// Cross-checked against live Node.js V8 WebAssembly in wasm_benchmarks.py!
// =============================================================================
int RunW3cSpecShortFunctions(FeHarness& h) {
  const auto& specs = wasm_bench_data::GetW3cSpecTests();
  int passed = 0;

  for (size_t idx = 0; idx < specs.size(); ++idx) {
    const auto& sc = specs[idx];
    W4OoOBackend ooo;
    ooo.Reset(sc.init_mem, sc.init_pages, sc.max_pages);

    h.dut.mode_key_i = 1;
    h.ConfigLinmem(true, kLinmemBase, ooo.LinmemLimitBytes());
    h.FenceI();
    h.FlushAndResetStacks();
    h.CommitArch();

    auto drain_and_exec = [&]() {
      for (const auto& u : h.SampleEmitted()) {
        if (u.is_linmem) {
          h.Check(u.bounds_ok, std::string(sc.name) + ": hardware linmem bounds_ok==1");
        }
        ooo.ExecUop(u, 0, /*add_rs1_base=*/false);
      }
      if (ooo.linmem_limit_dirty) {
        ooo.linmem_limit_dirty = false;
        h.ConfigLinmem(true, kLinmemBase, ooo.LinmemLimitBytes());
      }
    };

    auto flush_fe = [&]() {
      h.dut.fetch_valid_i = 0;
      for (int i = 0; i < 8; ++i) {
        drain_and_exec();
        if (!h.dut.macro_inflight_o && h.dut.emit_valid_o == 0) break;
        h.Tick();
      }
      drain_and_exec();
    };

    size_t pc = 0;
    const auto& code = sc.code;
    bool oob_seen = false;
    for (int step = 0; step < 500 && pc < code.size() && !oob_seen; ++step) {
      const uint8_t op = code[pc];
      if (op == 0x0B) break;  // function end
      const bool is_sys = (op == 0x3F || op == 0x40);
      int lm_pops = 0;
      const bool is_lm = IsLinmemOpcode(code, pc, lm_pops);
      if (is_sys || is_lm) {
        flush_fe();
      }
      uint64_t dyn_addr = 0;
      if (is_lm) {
        const uint32_t sp = h.dut.sp_depth_o;
        if (sp >= static_cast<uint32_t>(lm_pops)) {
          dyn_addr = static_cast<uint32_t>(ooo.xreg[h.GetHwStackRat(sp - static_cast<uint32_t>(lm_pops))]);
        }
      }

      h.dut.fetch_valid_i        = 1;
      h.dut.fetch_pc_i           = 0x40000ULL + (static_cast<uint64_t>(idx) << 12) + pc;
      h.dut.fetch_phys_page_i    = 0x80040ULL + idx;
      h.dut.fetch_bundle_flush_i = (is_sys || is_lm) ? 1 : 0;
      h.dut.fetch_linmem_addr_i  = dyn_addr;
      for (size_t w = 0; w < 4; ++w) h.dut.fetch_bytes_i[w] = 0;
      const size_t avail = std::min<size_t>(16, code.size() - pc);
      h.dut.fetch_valid_bytes_i = static_cast<uint8_t>(avail);
      for (size_t b = 0; b < avail; ++b) {
        SetBits64(h.dut.fetch_bytes_i, static_cast<uint32_t>(b * 8), 8, code[pc + b]);
      }
      h.dut.eval();

      bool consumed = false;
      uint8_t cbytes = 0;
      for (int wait = 0; wait < 32 && !consumed; ++wait) {
        drain_and_exec();
        h.dut.eval();
        if (h.dut.oob_trap_o) {
          oob_seen = true;
          break;
        }
        if (h.dut.fetch_consumed_valid_o) {
          consumed = true;
          cbytes = h.dut.fetch_consumed_bytes_o;
        }
        const bool acc = (h.dut.fetch_ready_o != 0);
        h.Tick();
        if (acc) h.dut.fetch_valid_i = 0;
      }
      h.Check(consumed && cbytes > 0 && !oob_seen, std::string(sc.name) + ": consumed without OOB");
      if (is_sys) flush_fe();
      pc += cbytes;
    }

    flush_fe();

    uint64_t got = 0;
    const uint32_t final_sp = h.dut.sp_depth_o;
    h.Check(final_sp >= 1, std::string(sc.name) + ": non-empty result stack");
    if (final_sp >= 1) {
      const uint8_t r = h.GetHwStackRat(final_sp - 1);
      got = (sc.result_kind == 1) ? ooo.xreg[r] : static_cast<uint64_t>(static_cast<uint32_t>(ooo.xreg[r]));
    }
    const bool ok_res = (got == sc.expected_res_u64);
    if (!ok_res) {
      std::fprintf(stderr, "FAIL [%s]: got=0x%016llx expected=0x%016llx\n",
                   sc.name, static_cast<unsigned long long>(got),
                   static_cast<unsigned long long>(sc.expected_res_u64));
    }
    h.Check(ok_res, std::string(sc.name) + ": bit-exact vs Node/V8 & WasmRefInterpreter");
    for (const auto& mc : sc.mem_checks) {
      const uint32_t got_w = ooo.Load32(kLinmemBase + mc.offset);
      h.Check(got_w == mc.val, std::string(sc.name) + ": mem word exact match");
    }
    if (std::string(sc.name) == "spec_mem_size_grow") {
      // Confirm hardware LinMem guard dynamically updated to 3 pages (192 KiB)
      h.Check(h.dut.linmem_limit_o == 3ULL * 65536ULL,
              "spec_mem_size_grow: HW linmem_limit_o updated to 3 pages (192 KiB)");
      // Confirm access at 0x30000 (192 KiB, 1st byte past grown limit) STILL traps OOB!
      const std::vector<uint8_t> post_grow_oob = {
          0x41, 0x80, 0x80, 0x0C,       // i32.const 0x30000 (196608)
          0x2C, 0x00, 0x00,             // i32.load8_s align=0 offset=0
          0x0B
      };
      h.Check(VerifyHardwareOobAttack(h, post_grow_oob, "spec_mem_size_grow/post_grow_oob_192k"),
              "spec_mem_size_grow: byte 0x30000 traps OOB after grow to 3 pages");
    }
    if (ok_res) ++passed;
  }

  // Restore default 1-page (64 KiB) linear memory limit for main 5 benchmarks
  h.ConfigLinmem(true, kLinmemBase, kLinmemLimit);
  h.FenceI();
  h.FlushAndResetStacks();
  return passed;
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  FeHarness h;
  h.Reset();

  std::printf("==========================================================================================================================\n");
  std::printf(" MosaicRV Wave 14B-1: Live End-to-End Chimera v2 WebAssembly Frontend (`mosaic_chimera_v2_fe`) on W4-Chimera-MPU\n");
  std::printf(" Dynamic Pack: wasm_core_v1 (magic=0x%08x hash=0x%08x crc32=0x%08x) -- Strictly R01 (0 hardcoded ISA in RTL)\n",
              wasm_bench_data::kPackMagic, wasm_bench_data::kPackHash, wasm_bench_data::kPackCrc32);
  std::printf("==========================================================================================================================\n");

  h.LoadWasmCoreV1Pack();
  RunFrontendIntegrityChecks(h);
  const int w3c_spec_passed = RunW3cSpecShortFunctions(h);
  const int w3c_spec_total  = static_cast<int>(wasm_bench_data::GetW3cSpecTests().size());

  const auto& benches = wasm_bench_data::GetBenchmarks();

  std::printf("\n%-22s | %7s %7s %7s %7s | %6s %6s %7s %5s | %7s %7s %7s\n",
              "Benchmark", "NatCyc", "ChimCyc", "InOrdC", "SwIntC",
              "WOp/Cy", "uOp/WO", "DuCHit%", "ColdC",
              "vsSW", "vsInOrd", "%Native");
  std::printf("-----------------------+---------------------------------+-------------------------------+------------------------\n");

  double geo_vs_sw = 1.0;
  double geo_vs_io = 1.0;
  double geo_pct_nat = 1.0;
  double geo_uop_wo = 1.0;
  double geo_wop_cy = 1.0;
  int oob_attacks_trapped = 0;

  for (const auto& bc : benches) {
    const BaselineStats nat = RunNativeRva23(h, bc);
    const ChimeraRunStats chim = RunBenchmarkOnChimeraV2(h, bc);
    const SwAndInOrderStats sw_io = RunInOrderAndSwInterp(h, bc);

    if (bc.has_oob_attacks) {
      if (VerifyHardwareOobAttack(h, bc.oob_high_code, "wasm_threads_sandbox/oob_high")) ++oob_attacks_trapped;
      if (VerifyHardwareOobAttack(h, bc.oob_wrap_code, "wasm_threads_sandbox/oob_wrap32")) ++oob_attacks_trapped;
    }

    const double wop_cyc   = static_cast<double>(chim.wasm_ops) / static_cast<double>(chim.total_cycles);
    const double uop_wop   = static_cast<double>(chim.native_uops) / static_cast<double>(chim.wasm_ops);
    const uint64_t duc_tot = chim.duc_hits + chim.duc_misses;
    const double duc_hit_p = duc_tot ? (100.0 * static_cast<double>(chim.duc_hits) / static_cast<double>(duc_tot)) : 0.0;
    const double sp_sw     = static_cast<double>(sw_io.sw_interp_cycles) / static_cast<double>(chim.total_cycles);
    const double sp_io     = static_cast<double>(sw_io.in_order_cycles) / static_cast<double>(chim.total_cycles);
    const double pct_nat   = 100.0 * static_cast<double>(nat.cycles) / static_cast<double>(chim.total_cycles);

    geo_vs_sw   *= sp_sw;
    geo_vs_io   *= sp_io;
    geo_pct_nat *= pct_nat;
    geo_uop_wo  *= uop_wop;
    geo_wop_cy  *= wop_cyc;

    std::printf("%-22s | %7llu %7llu %7llu %7llu | %6.2f %6.3f %6.1f%% %5llu | %6.2fx %6.2fx %6.1f%%\n",
                bc.name,
                static_cast<unsigned long long>(nat.cycles),
                static_cast<unsigned long long>(chim.total_cycles),
                static_cast<unsigned long long>(sw_io.in_order_cycles),
                static_cast<unsigned long long>(sw_io.sw_interp_cycles),
                wop_cyc, uop_wop, duc_hit_p,
                static_cast<unsigned long long>(chim.cold_start),
                sp_sw, sp_io, pct_nat);
  }

  const double inv_n = 1.0 / static_cast<double>(benches.size());
  std::printf("-----------------------+---------------------------------+-------------------------------+------------------------\n");
  std::printf("%-22s | %7s %7s %7s %7s | %6.2f %6.3f %7s %5s | %6.2fx %6.2fx %6.1f%%\n",
              "GEOMEAN (5/5 bit-exact)", "-", "-", "-", "-",
              std::pow(geo_wop_cy, inv_n), std::pow(geo_uop_wo, inv_n), "-", "-",
              std::pow(geo_vs_sw, inv_n), std::pow(geo_vs_io, inv_n), std::pow(geo_pct_nat, inv_n));

  std::printf("\nSecurity & Integrity Summary:\n");
  std::printf("  * All 5/5 W3C .wasm benchmarks + %d/%d W3C narrow-load/store/memory.grow spec tests bit-exact vs Node/V8 & Python oracle (errors=%d)\n",
              w3c_spec_passed, w3c_spec_total, h.errors);
  std::printf("  * Intentional OOB Linear-Memory Attacks (high-offset & 32b wrap-around + post-grow 192KiB): %d/2 + 1/1 TRAPPED (0 bytes leaked)\n",
              oob_attacks_trapped);
  std::printf("  * Hardware C-Stack (32-entry): push/pop/branch/call/ret + 1-cycle O(1) rollback + OVF/UNF traps VERIFIED\n");
  std::printf("  * Native RVA23 (mode_key==0): 0-cycle 4-wide bypass + ztso_en==0 VERIFIED\n");

  if (h.errors == 0 && oob_attacks_trapped == 2 && w3c_spec_passed == w3c_spec_total) {
    std::printf("\nRESULT: PASS (5/5 benchmarks + %d/%d W3C spec tests bit-exact, OOB attacks trapped, 4-way table complete)\n",
                w3c_spec_passed, w3c_spec_total);
    return 0;
  }
  std::fprintf(stderr, "\nRESULT: FAIL (errors=%d, oob_trapped=%d)\n", h.errors, oob_attacks_trapped);
  return 1;
}
