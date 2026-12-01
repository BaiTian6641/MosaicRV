// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Wave 15B-2 Live End-to-End Verilator Verification Suite for
// Symmetric Dual-Slice Split/Merge Chimera v2 Pod Frontend
// (`mosaic_chimera_pod_fe`, parameterized for BOTH `W2 Pod` `1+1` and
// `W4 Pod` `2+2`).
//
// Compile with `-DPOD_SLICE_W=1` (`W2 Pod`: 1+1 Split <-> 2W Fused) or
// `-DPOD_SLICE_W=2` (`W4 Pod`: 2+2 Split <-> 4W Fused).
//
// Verifies:
//   1. Split Concurrency & Zero-Stall Isolation:
//      Slice 0 executes a hard real-time native RVA23 control loop
//      (`s0_mode_key_i == 0`, 0-cycle bypass, `SLICE_EMIT_W` insns/cyc, 0 stalls)
//      AT THE EXACT SAME CLOCK CYCLES Slice 1 runs all 5/5 real W3C `.wasm`
//      benchmarks (dynamically loaded from `wasm_core_v1.json`, strictly R01)
//      AND suffers intentional OOB memory attacks (`0x10000`, `0xFFFFFFF0+0x20`)
//      + rollbacks + flushes. Proves Slice 1 traps every OOB attack (0 bytes
//      leaked) while Slice 0 completes with 0 extra cycles and 0 corruption.
//   2. Live `SPLIT -> FUSE -> SPLIT` Quiesce & Stack-RAT Flush Transitions:
//      Verifies clean `POD_QUIESCE_FUS` / `POD_QUIESCE_SPL` handshake, zero
//      stale speculative `Stack-RAT` / `C-Stack` survival, fused native bypass
//      (`2`-wide / `4`-wide at 0-cycle latency), `fused_sp_delta_o` +
//      `fused_linmem_*_o` forwarding, and Group-1 Fused OOB trap immunity.
//   3. Fused Bit-Exact Wasm Execution (`5/5`) & Real Cycle Throughput:
//      Executes all 5/5 W3C `.wasm` benchmarks in Fused `1+1` (`W2 Pod`) /
//      `2+2` (`W4 Pod`) mode, proves 100% bit-exact results & linear memory vs
//      Python `WasmRefInterpreter`, and measures real cycle speedup over
//      single-slice (`1`-wide / `2`-wide) execution.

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
#include <type_traits>
#include <vector>

#include "Vmosaic_chimera_pod_fe.h"
#include "wasm_bench_data.h"

#ifndef POD_SLICE_W
#define POD_SLICE_W 2
#endif

namespace {

constexpr uint32_t SLICE_W      = static_cast<uint32_t>(POD_SLICE_W);
constexpr uint32_t POD_W        = 2u * SLICE_W;
constexpr uint64_t kLinmemBase  = 0x80000000ULL;
constexpr uint64_t kLinmemLimit = 65536ULL;  // 1 Wasm page = 64 KiB
constexpr uint32_t kHwCapsFull  = 0x000FFF00u | 0xFFu;

// Pod FSM states (matching mosaic_chimera_pod_fe.sv)
constexpr uint8_t POD_SPLIT       = 0;
constexpr uint8_t POD_QUIESCE_FUS = 1;
constexpr uint8_t POD_FUSED       = 2;
constexpr uint8_t POD_QUIESCE_SPL = 3;

// Native RVA23 uop classes (matching mosaic_chimera_emitter)
constexpr uint8_t UOP_ALU    = 0;
constexpr uint8_t UOP_BRANCH = 1;
constexpr uint8_t UOP_MULDIV = 2;
constexpr uint8_t UOP_LOAD   = 3;
constexpr uint8_t UOP_STORE  = 4;
constexpr uint8_t UOP_FP     = 6;
constexpr uint8_t UOP_VEC    = 7;

// Register domains
constexpr uint8_t DOM_FP  = 1;

// Memory access sizes
constexpr uint8_t MSZ_8B = 3;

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

// Native RVA23 FP/Zfa opcodes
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

// C-Stack generic commands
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

constexpr uint8_t XCMD_STAGE    = 1;
constexpr uint8_t XCMD_VALIDATE = 2;
constexpr uint8_t XCMD_ACTIVATE = 3;
constexpr uint8_t XCMD_ENTER    = 4;

constexpr uint8_t PACK_ACTIVE      = 3;
constexpr uint8_t FAULT_LINMEM_OOB = 24;

// =============================================================================
// Unified Scalar / VlWide Bit Helpers (handles SLICE_W=1 & SLICE_W=2 seamlessly)
// =============================================================================
template <typename T, std::enable_if_t<std::is_integral<T>::value, int> = 0>
uint64_t GetBits64(T v, uint32_t bit_lsb, uint32_t width) {
  const uint64_t u = static_cast<uint64_t>(v);
  if (bit_lsb >= 64u) return 0ULL;
  const uint64_t shifted = u >> bit_lsb;
  if (width >= 64u) return shifted;
  return shifted & ((1ULL << width) - 1ULL);
}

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

template <typename T, std::enable_if_t<std::is_integral<T>::value, int> = 0>
void SetBits64(T& v, uint32_t bit_lsb, uint32_t width, uint64_t val) {
  uint64_t u = static_cast<uint64_t>(v);
  const uint64_t mask = (width >= 64u) ? ~0ULL : ((1ULL << width) - 1ULL);
  u &= ~(mask << bit_lsb);
  u |= (val & mask) << bit_lsb;
  v = static_cast<T>(u);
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

template <typename T, std::enable_if_t<std::is_integral<T>::value, int> = 0>
void ZeroVal(T& v) {
  v = 0;
}

template <size_t N>
void ZeroVal(VlWide<N>& w) {
  for (size_t i = 0; i < N; ++i) w[i] = 0;
}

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
};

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
  const double r = std::rint(a);
  if (r == 0.0 && std::signbit(a)) return -0.0;
  return r;
}

// =============================================================================
// Matched OoO Architectural & Cycle-Accurate Backend (parameterized by width)
// =============================================================================
struct PodOoOBackend {
  uint8_t alu_cap = 4;
  uint8_t lsu_cap = 2;
  uint8_t fp_cap  = 2;

  std::array<uint64_t, 64> xreg{};
  std::array<uint64_t, 64> freg{};
  std::array<std::array<uint32_t, 4>, 64> vreg{};
  std::vector<uint8_t> linmem;

  std::array<uint64_t, 64> x_rdy{};
  std::array<uint64_t, 64> f_rdy{};
  std::array<uint64_t, 64> v_rdy{};
  uint64_t mem_store_rdy  = 0;
  uint64_t ztso_fence_rdy = 0;
  uint64_t max_retire_cyc = 0;
  uint64_t total_uops     = 0;

  std::map<uint64_t, uint8_t> alu_used;
  std::map<uint64_t, uint8_t> lsu_used;
  std::map<uint64_t, uint8_t> fp_used;
  std::map<uint64_t, uint8_t> md_used;
  std::map<uint64_t, uint8_t> vec_used;

  explicit PodOoOBackend(uint32_t width)
      : alu_cap(static_cast<uint8_t>(std::max<uint32_t>(1u, width))),
        lsu_cap(static_cast<uint8_t>(std::max<uint32_t>(1u, width / 2u))),
        fp_cap(static_cast<uint8_t>(std::max<uint32_t>(1u, width / 2u))),
        linmem(kLinmemLimit, 0) {}

  void Reset(const std::vector<uint8_t>& init_mem) {
    xreg.fill(0);
    freg.fill(0);
    for (auto& v : vreg) v = {0, 0, 0, 0};
    linmem.assign(kLinmemLimit, 0);
    if (!init_mem.empty()) {
      std::memcpy(linmem.data(), init_mem.data(), std::min(init_mem.size(), linmem.size()));
    }
    x_rdy.fill(0);
    f_rdy.fill(0);
    v_rdy.fill(0);
    mem_store_rdy  = 0;
    ztso_fence_rdy = 0;
    max_retire_cyc = 0;
    total_uops     = 0;
    alu_used.clear();
    lsu_used.clear();
    fp_used.clear();
    md_used.clear();
    vec_used.clear();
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
    while ((x & 0x80000000u) == 0) {
      ++n;
      x <<= 1;
    }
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
    uint64_t src_rdy = disp_c;
    auto dep_x = [&](uint8_t r) { if (r != 0) src_rdy = std::max(src_rdy, x_rdy[r]); };
    auto dep_f = [&](uint8_t r) { src_rdy = std::max(src_rdy, f_rdy[r]); };
    auto dep_v = [&](uint8_t r) { src_rdy = std::max(src_rdy, v_rdy[r]); };

    uint64_t issue_c = src_rdy;
    uint64_t comp_c  = src_rdy + 1;

    if (u.cls == UOP_ALU || u.cls == UOP_BRANCH) {
      dep_x(u.rs1);
      if (!u.use_imm) dep_x(u.rs2);
      issue_c = AllocPort(alu_used, src_rdy, alu_cap);
      comp_c  = issue_c + 1;
      if (u.cls == UOP_ALU && u.rd != 0) x_rdy[u.rd] = comp_c;
    } else if (u.cls == UOP_MULDIV) {
      dep_x(u.rs1);
      dep_x(u.rs2);
      issue_c = AllocPort(md_used, src_rdy, 1);
      comp_c  = issue_c + 3;
      if (u.rd != 0) x_rdy[u.rd] = comp_c;
    } else if (u.cls == UOP_FP) {
      if (!u.use_imm) {
        dep_f(u.rs1);
        dep_f(u.rs2);
      }
      issue_c = AllocPort(fp_used, src_rdy, fp_cap);
      comp_c  = issue_c + (u.op == FP_SGNJ || u.op == FP_MV_W ? 1ULL : 3ULL);
      f_rdy[u.rd] = comp_c;
    } else if (u.cls == UOP_LOAD && !u.is_amo) {
      dep_x(u.rs1);
      if (u.ztso || u.amo_aq) src_rdy = std::max(src_rdy, mem_store_rdy);
      issue_c = AllocPort(lsu_used, src_rdy, lsu_cap);
      comp_c  = issue_c + 2;
      if (u.dom == DOM_FP) f_rdy[u.rd] = comp_c;
      else if (u.rd != 0) x_rdy[u.rd] = comp_c;
    } else if (u.cls == UOP_STORE) {
      dep_x(u.rs1);
      if (u.dom == DOM_FP) dep_f(u.rs2);
      else dep_x(u.rs2);
      if (u.ztso || u.amo_rl) src_rdy = std::max(src_rdy, ztso_fence_rdy);
      issue_c = AllocPort(lsu_used, src_rdy, lsu_cap);
      comp_c  = issue_c + 1;
      mem_store_rdy = std::max(mem_store_rdy, comp_c);
    } else if (u.is_amo) {
      dep_x(u.rs1);
      dep_x(u.rs2);
      dep_x(u.rs3);
      src_rdy = std::max({src_rdy, mem_store_rdy, ztso_fence_rdy});
      issue_c = AllocPort(lsu_used, src_rdy, lsu_cap);
      comp_c  = issue_c + 5;
      if (u.rd != 0) x_rdy[u.rd] = comp_c;
      mem_store_rdy  = std::max(mem_store_rdy, comp_c);
      ztso_fence_rdy = std::max(ztso_fence_rdy, comp_c);
    } else if (u.cls == UOP_VEC) {
      if (u.is_linmem && !u.store_auth) {
        dep_x(u.rs1);
        issue_c = AllocPort(lsu_used, src_rdy, lsu_cap);
        comp_c  = issue_c + 2;
        v_rdy[u.rd] = comp_c;
      } else if (u.is_linmem && u.store_auth) {
        dep_x(u.rs1);
        dep_v(u.rs2);
        issue_c = AllocPort(lsu_used, src_rdy, lsu_cap);
        comp_c  = issue_c + 1;
        mem_store_rdy = std::max(mem_store_rdy, comp_c);
      } else if (u.op == VEC_OP_SPLAT) {
        dep_x(u.rs1);
        issue_c = AllocPort(vec_used, src_rdy, 1);
        comp_c  = issue_c + 1;
        v_rdy[u.rd] = comp_c;
      } else {
        dep_v(u.rs1);
        dep_v(u.rs2);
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
      } else {
        const uint32_t val = Load32(ea);
        if (u.rd != 0) xreg[u.rd] = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(val)));
      }
    } else if (u.cls == UOP_STORE) {
      const uint64_t ea = eff_ea();
      if (u.dom == DOM_FP && u.mem_size == MSZ_8B) {
        Store64(ea, freg[u.rs2]);
      } else {
        Store32(ea, static_cast<uint32_t>(xreg[u.rs2]));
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
// Hard Real-Time Native RVA23 Background Monitor for Slice 0 (Split Concurrency)
// =============================================================================
struct NativeRtMonitor {
  bool     active        = false;
  uint64_t next_pc       = 0x40000000ULL;
  uint64_t total_insns   = 0;
  uint64_t active_cycles = 0;
  uint64_t stall_cycles  = 0;
  uint64_t corrupt_count = 0;
};

// =============================================================================
// Live Verilator Driver for `mosaic_chimera_pod_fe`
// =============================================================================
class PodHarness {
 public:
  Vmosaic_chimera_pod_fe dut;
  NativeRtMonitor rt_s0;
  NativeRtMonitor rt_s1;
  int errors = 0;
  uint64_t cycles = 0;

  void Check(bool cond, const std::string& msg) {
    if (!cond) {
      std::fprintf(stderr, "[FAIL cyc=%llu W=%u] %s\n",
                   static_cast<unsigned long long>(cycles), SLICE_W, msg.c_str());
      ++errors;
    }
  }

  void ClearInputs() {
    dut.clk_i             = 0;
    dut.rst_n_i           = 1;
    dut.fused_active_i    = 0;
    dut.fused_pair_mode_i = 0;
    dut.hw_caps_i         = kHwCapsFull;

    // Slice 0
    dut.s0_mode_key_i           = 0;
    dut.s0_flush_i              = 0;
    dut.s0_out_ready_i          = 1;
    dut.s0_native_valid_i       = 0;
    ZeroVal(dut.s0_native_pc_i);
    ZeroVal(dut.s0_native_insn_i);
    dut.s0_cfg_valid_i          = 0;
    dut.s0_cfg_op_i             = 0;
    dut.s0_cfg_idx_i            = 0;
    dut.s0_cfg_subword_i        = 0;
    dut.s0_cfg_data_i           = 0;
    dut.s0_xcmd_valid_i         = 0;
    dut.s0_xcmd_op_i            = 0;
    dut.s0_xcmd_arg_i           = 0;
    dut.s0_linmem_cfg_we_i      = 0;
    dut.s0_linmem_cfg_en_i      = 0;
    dut.s0_linmem_base_i        = 0;
    dut.s0_linmem_limit_i       = 0;
    dut.s0_fence_i_i            = 0;
    dut.s0_coh_inv_valid_i      = 0;
    dut.s0_coh_inv_addr_i       = 0;
    dut.s0_ckpt_save_i          = 0;
    dut.s0_ckpt_save_id_i       = 0;
    dut.s0_arch_commit_i        = 0;
    dut.s0_rollback_valid_i     = 0;
    dut.s0_rollback_to_arch_i   = 0;
    dut.s0_rollback_ckpt_id_i   = 0;
    dut.s0_fetch_valid_i        = 0;
    dut.s0_fetch_pc_i           = 0;
    ZeroVal(dut.s0_fetch_bytes_i);
    dut.s0_fetch_valid_bytes_i  = 0;
    dut.s0_fetch_asid_i         = 1;
    dut.s0_fetch_phys_page_i    = 0x80000ULL;
    dut.s0_fetch_code_gen_i     = 1;
    dut.s0_fetch_exec_perm_ok_i = 1;
    dut.s0_fetch_bundle_flush_i = 0;
    dut.s0_fetch_linmem_addr_i  = 0;
    dut.s0_cstack_cmd_valid_i   = 0;
    dut.s0_cstack_cmd_op_i      = 0;
    dut.s0_cstack_cmd_depth_i   = 0;
    dut.s0_cstack_cmd_cond_i    = 0;
    dut.s0_cstack_cmd_taken_i   = 0;
    dut.s0_cstack_cmd_arity_i   = 0;
    dut.s0_cstack_cmd_cont_pc_i = 0;
    dut.s0_cstack_cmd_end_pc_i  = 0;

    // Slice 1
    dut.s1_mode_key_i           = 1;
    dut.s1_flush_i              = 0;
    dut.s1_out_ready_i          = 1;
    dut.s1_native_valid_i       = 0;
    ZeroVal(dut.s1_native_pc_i);
    ZeroVal(dut.s1_native_insn_i);
    dut.s1_cfg_valid_i          = 0;
    dut.s1_cfg_op_i             = 0;
    dut.s1_cfg_idx_i            = 0;
    dut.s1_cfg_subword_i        = 0;
    dut.s1_cfg_data_i           = 0;
    dut.s1_xcmd_valid_i         = 0;
    dut.s1_xcmd_op_i            = 0;
    dut.s1_xcmd_arg_i           = 0;
    dut.s1_linmem_cfg_we_i      = 0;
    dut.s1_linmem_cfg_en_i      = 0;
    dut.s1_linmem_base_i        = 0;
    dut.s1_linmem_limit_i       = 0;
    dut.s1_fence_i_i            = 0;
    dut.s1_coh_inv_valid_i      = 0;
    dut.s1_coh_inv_addr_i       = 0;
    dut.s1_ckpt_save_i          = 0;
    dut.s1_ckpt_save_id_i       = 0;
    dut.s1_arch_commit_i        = 0;
    dut.s1_rollback_valid_i     = 0;
    dut.s1_rollback_to_arch_i   = 0;
    dut.s1_rollback_ckpt_id_i   = 0;
    dut.s1_fetch_valid_i        = 0;
    dut.s1_fetch_pc_i           = 0;
    ZeroVal(dut.s1_fetch_bytes_i);
    dut.s1_fetch_valid_bytes_i  = 0;
    dut.s1_fetch_asid_i         = 2;
    dut.s1_fetch_phys_page_i    = 0x90000ULL;
    dut.s1_fetch_code_gen_i     = 1;
    dut.s1_fetch_exec_perm_ok_i = 1;
    dut.s1_fetch_bundle_flush_i = 0;
    dut.s1_fetch_linmem_addr_i  = 0;
    dut.s1_cstack_cmd_valid_i   = 0;
    dut.s1_cstack_cmd_op_i      = 0;
    dut.s1_cstack_cmd_depth_i   = 0;
    dut.s1_cstack_cmd_cond_i    = 0;
    dut.s1_cstack_cmd_taken_i   = 0;
    dut.s1_cstack_cmd_arity_i   = 0;
    dut.s1_cstack_cmd_cont_pc_i = 0;
    dut.s1_cstack_cmd_end_pc_i  = 0;
  }

  void DriveAndCheckRtSlice0() {
    if (!rt_s0.active) return;
    dut.s0_mode_key_i     = 0;
    dut.s0_out_ready_i    = 1;
    dut.s0_native_valid_i = static_cast<uint8_t>((1u << SLICE_W) - 1u);
    std::array<uint64_t, 2> exp_pc{};
    std::array<uint32_t, 2> exp_insn{};
    for (uint32_t k = 0; k < SLICE_W; ++k) {
      exp_pc[k]   = rt_s0.next_pc + static_cast<uint64_t>(k * 4u);
      // Real RVA23 ADDI x(1+(k&7)), x0, imm encoding (0-cycle bypass check)
      const uint32_t imm = static_cast<uint32_t>((rt_s0.total_insns + k) & 0xFFFu);
      const uint32_t rd  = 1u + ((rt_s0.active_cycles + k) & 7u);
      exp_insn[k] = (imm << 20) | (rd << 7) | 0x13u;
      SetBits64(dut.s0_native_pc_i, k * 64u, 64u, exp_pc[k]);
      SetBits64(dut.s0_native_insn_i, k * 32u, 32u, exp_insn[k]);
    }
    dut.eval();
    ++rt_s0.active_cycles;
    const uint8_t exp_vmask = static_cast<uint8_t>((1u << SLICE_W) - 1u);
    if (!dut.s0_native_ready_o || dut.s0_native_out_valid_o != exp_vmask) {
      ++rt_s0.stall_cycles;
      Check(false, "Split RT Slice 0 stalled or dropped native bypass during Slice 1 Wasm/OOB!");
    }
    if (dut.s0_trap_valid_o || dut.s0_oob_trap_o || dut.s0_emit_valid_o != 0 || dut.s0_ztso_en_o) {
      ++rt_s0.corrupt_count;
      Check(false, "Split RT Slice 0 saw spurious Chimera trap/emit/ztso!");
    }
    for (uint32_t k = 0; k < SLICE_W; ++k) {
      const uint64_t got_pc   = GetBits64(dut.s0_native_out_pc_o, k * 64u, 64u);
      const uint32_t got_insn = static_cast<uint32_t>(GetBits64(dut.s0_native_out_insn_o, k * 32u, 32u));
      if (got_pc != exp_pc[k] || got_insn != exp_insn[k]) {
        ++rt_s0.corrupt_count;
        Check(false, "Split RT Slice 0 PC/insn corrupted during Slice 1 Wasm/OOB!");
      }
    }
    rt_s0.next_pc     += static_cast<uint64_t>(SLICE_W * 4u);
    rt_s0.total_insns += SLICE_W;
  }

  void DriveAndCheckRtSlice1() {
    if (!rt_s1.active) return;
    dut.s1_mode_key_i     = 0;
    dut.s1_out_ready_i    = 1;
    dut.s1_native_valid_i = static_cast<uint8_t>((1u << SLICE_W) - 1u);
    std::array<uint64_t, 2> exp_pc{};
    std::array<uint32_t, 2> exp_insn{};
    for (uint32_t k = 0; k < SLICE_W; ++k) {
      exp_pc[k]   = rt_s1.next_pc + static_cast<uint64_t>(k * 4u);
      const uint32_t imm = static_cast<uint32_t>((rt_s1.total_insns + k + 0x100u) & 0xFFFu);
      const uint32_t rd  = 1u + ((rt_s1.active_cycles + k + 3u) & 7u);
      exp_insn[k] = (imm << 20) | (rd << 7) | 0x13u;
      SetBits64(dut.s1_native_pc_i, k * 64u, 64u, exp_pc[k]);
      SetBits64(dut.s1_native_insn_i, k * 32u, 32u, exp_insn[k]);
    }
    dut.eval();
    ++rt_s1.active_cycles;
    const uint8_t exp_vmask = static_cast<uint8_t>((1u << SLICE_W) - 1u);
    if (!dut.s1_native_ready_o || dut.s1_native_out_valid_o != exp_vmask) {
      ++rt_s1.stall_cycles;
      Check(false, "Swapped Split RT Slice 1 stalled or dropped native bypass during Slice 0 Wasm/OOB!");
    }
    if (dut.s1_trap_valid_o || dut.s1_oob_trap_o || dut.s1_emit_valid_o != 0 || dut.s1_ztso_en_o) {
      ++rt_s1.corrupt_count;
      Check(false, "Swapped Split RT Slice 1 saw spurious Chimera trap/emit/ztso!");
    }
    for (uint32_t k = 0; k < SLICE_W; ++k) {
      const uint64_t got_pc   = GetBits64(dut.s1_native_out_pc_o, k * 64u, 64u);
      const uint32_t got_insn = static_cast<uint32_t>(GetBits64(dut.s1_native_out_insn_o, k * 32u, 32u));
      if (got_pc != exp_pc[k] || got_insn != exp_insn[k]) {
        ++rt_s1.corrupt_count;
        Check(false, "Swapped Split RT Slice 1 PC/insn corrupted during Slice 0 Wasm/OOB!");
      }
    }
    rt_s1.next_pc     += static_cast<uint64_t>(SLICE_W * 4u);
    rt_s1.total_insns += SLICE_W;
  }

  void Tick() {
    DriveAndCheckRtSlice0();
    DriveAndCheckRtSlice1();
    dut.clk_i = 0;
    dut.eval();
    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
    ++cycles;
  }

  void Reset() {
    rt_s0.active = false;
    rt_s1.active = false;
    ClearInputs();
    dut.rst_n_i = 0;
    for (int i = 0; i < 4; ++i) Tick();
    dut.rst_n_i = 1;
    dut.eval();
  }

  void SendXcmd(int slice, uint8_t op, uint64_t arg = 0) {
    if (slice == 0) {
      dut.s0_xcmd_valid_i = 1;
      dut.s0_xcmd_op_i    = op;
      dut.s0_xcmd_arg_i   = arg;
      Tick();
      dut.s0_xcmd_valid_i = 0;
    } else {
      dut.s1_xcmd_valid_i = 1;
      dut.s1_xcmd_op_i    = op;
      dut.s1_xcmd_arg_i   = arg;
      Tick();
      dut.s1_xcmd_valid_i = 0;
    }
    dut.eval();
  }

  void SendCfg(int slice, uint8_t op, uint16_t idx, uint8_t sw, uint64_t data) {
    if (slice == 0) {
      dut.s0_cfg_valid_i   = 1;
      dut.s0_cfg_op_i      = op;
      dut.s0_cfg_idx_i     = idx;
      dut.s0_cfg_subword_i = sw;
      dut.s0_cfg_data_i    = data;
      Tick();
      dut.s0_cfg_valid_i   = 0;
    } else {
      dut.s1_cfg_valid_i   = 1;
      dut.s1_cfg_op_i      = op;
      dut.s1_cfg_idx_i     = idx;
      dut.s1_cfg_subword_i = sw;
      dut.s1_cfg_data_i    = data;
      Tick();
      dut.s1_cfg_valid_i   = 0;
    }
    dut.eval();
  }

  void ConfigLinmem(int slice, bool en, uint64_t base, uint64_t limit) {
    if (slice == 0) {
      dut.s0_linmem_cfg_we_i = 1;
      dut.s0_linmem_cfg_en_i = en ? 1 : 0;
      dut.s0_linmem_base_i   = base;
      dut.s0_linmem_limit_i  = limit;
      Tick();
      dut.s0_linmem_cfg_we_i = 0;
    } else {
      dut.s1_linmem_cfg_we_i = 1;
      dut.s1_linmem_cfg_en_i = en ? 1 : 0;
      dut.s1_linmem_base_i   = base;
      dut.s1_linmem_limit_i  = limit;
      Tick();
      dut.s1_linmem_cfg_we_i = 0;
    }
    dut.eval();
  }

  void LoadWasmCoreV1Pack(int slice) {
    SendXcmd(slice, XCMD_STAGE);
    Check((slice == 0 ? dut.s0_xcmd_ok_o : dut.s1_xcmd_ok_o) == 1, "STAGE xcmd_ok");

    SendCfg(slice, CFG_MANIFEST, 0, 0, wasm_bench_data::kManifestSw0);
    SendCfg(slice, CFG_MANIFEST, 0, 1, wasm_bench_data::kManifestSw1);
    SendCfg(slice, CFG_MANIFEST, 0, 2, wasm_bench_data::kManifestSw2);
    SendCfg(slice, CFG_MANIFEST, 0, 3, wasm_bench_data::kManifestSw3);

    SendCfg(slice, CFG_LUT_CTRL, 0, 0, wasm_bench_data::kLutCtrlWord);
    for (const auto& e : wasm_bench_data::GetLutEntries()) {
      SendCfg(slice, CFG_LUT_ENTRY, e.idx, 0, e.sw0);
      SendCfg(slice, CFG_LUT_ENTRY, e.idx, 1, e.sw1);
      SendCfg(slice, CFG_LUT_ENTRY, e.idx, 2, e.sw2);
    }

    for (const auto& e : wasm_bench_data::GetCamEntries()) {
      const uint16_t cam_idx = static_cast<uint16_t>(e.idx) << 5;
      SendCfg(slice, CFG_CAM, cam_idx, 0, e.mask);
      SendCfg(slice, CFG_CAM, cam_idx, 1, e.pat);
      SendCfg(slice, CFG_CAM, cam_idx, 2, e.ctrl);
      SendCfg(slice, CFG_CAM, cam_idx, 3, e.desc);
      SendCfg(slice, CFG_CAM, cam_idx, 4, e.imm);
    }

    const auto& prog = wasm_bench_data::GetParseVmProg();
    for (size_t pc = 0; pc < prog.size(); ++pc) {
      SendCfg(slice, CFG_PARSE_PROG, static_cast<uint16_t>(pc), 0, prog[pc]);
    }

    for (const auto& t : wasm_bench_data::GetTplEntries()) {
      SendCfg(slice, CFG_EMIT_TPL, t.idx, 0, t.word);
    }

    SendXcmd(slice, XCMD_VALIDATE);
    Check((slice == 0 ? dut.s0_xcmd_ok_o : dut.s1_xcmd_ok_o) == 1, "VALIDATE wasm_core_v1 passed");
    SendXcmd(slice, XCMD_ACTIVATE);
    Check((slice == 0 ? dut.s0_xcmd_ok_o : dut.s1_xcmd_ok_o) == 1, "ACTIVATE wasm_core_v1 passed");
    for (int t = 0; t < 8; ++t) {
      const uint8_t st = (slice == 0) ? dut.s0_pack_state_o : dut.s1_pack_state_o;
      if (st == PACK_ACTIVE) break;
      Tick();
    }
    Check((slice == 0 ? dut.s0_pack_state_o : dut.s1_pack_state_o) == PACK_ACTIVE,
          "Pack reached PACK_ACTIVE");
    SendXcmd(slice, XCMD_ENTER);
    Check((slice == 0 ? dut.s0_chimera_entered_o : dut.s1_chimera_entered_o) == 1,
          "ENTER active");

    ConfigLinmem(slice, true, kLinmemBase, kLinmemLimit);
    Check((slice == 0 ? dut.s0_linmem_en_o : dut.s1_linmem_en_o) == 1, "LinMem configured");
  }

  void TransitionToFused() {
    dut.s0_fetch_valid_i  = 0;
    dut.s1_fetch_valid_i  = 0;
    dut.fused_pair_mode_i = 0;
    dut.fused_active_i    = 1;
    bool saw_quiesce = false;
    for (int i = 0; i < 16; ++i) {
      Tick();
      if (dut.pod_state_o == POD_QUIESCE_FUS) {
        saw_quiesce = true;
        Check(dut.pod_quiescing_o == 1 && dut.pod_emit_valid_o == 0 && dut.pod_ztso_en_o == 0,
              "POD_QUIESCE_FUS halts emission & ztso");
      }
      if (dut.pod_state_o == POD_FUSED) break;
    }
    Check(saw_quiesce, "SPLIT->FUSE passed through POD_QUIESCE_FUS");
    Check(dut.pod_state_o == POD_FUSED && dut.pod_fused_o == 1, "Entered POD_FUSED");
    Check(dut.s0_sp_depth_o == dut.s0_arch_sp_depth_o, "Post-FUSE quiesce: s0 Stack-RAT clean");
    Check(dut.s1_sp_depth_o == dut.s1_arch_sp_depth_o, "Post-FUSE quiesce: s1 Stack-RAT clean");
  }

  void TransitionToSplit() {
    dut.s0_fetch_valid_i  = 0;
    dut.s1_fetch_valid_i  = 0;
    dut.fused_pair_mode_i = 0;
    dut.fused_active_i    = 0;
    bool saw_quiesce = false;
    for (int i = 0; i < 16; ++i) {
      Tick();
      if (dut.pod_state_o == POD_QUIESCE_SPL) {
        saw_quiesce = true;
        Check(dut.pod_quiescing_o == 1 && dut.pod_emit_valid_o == 0 && dut.pod_ztso_en_o == 0,
              "POD_QUIESCE_SPL halts emission & ztso");
      }
      if (dut.pod_state_o == POD_SPLIT) break;
    }
    Check(saw_quiesce, "FUSE->SPLIT passed through POD_QUIESCE_SPL");
    Check(dut.pod_state_o == POD_SPLIT && dut.pod_fused_o == 0, "Returned to POD_SPLIT");
    Check(dut.s0_sp_depth_o == dut.s0_arch_sp_depth_o, "Post-SPLIT quiesce: s0 Stack-RAT clean");
    Check(dut.s1_sp_depth_o == dut.s1_arch_sp_depth_o, "Post-SPLIT quiesce: s1 Stack-RAT clean");
  }

  void FlushAndResetSlice(int slice) {
    if (slice == 0) {
      dut.s0_flush_i            = 1;
      dut.s0_rollback_valid_i   = 1;
      dut.s0_rollback_to_arch_i = 1;
      Tick();
      dut.s0_flush_i            = 0;
      dut.s0_rollback_valid_i   = 0;
      dut.s0_rollback_to_arch_i = 0;
    } else {
      dut.s1_flush_i            = 1;
      dut.s1_rollback_valid_i   = 1;
      dut.s1_rollback_to_arch_i = 1;
      Tick();
      dut.s1_flush_i            = 0;
      dut.s1_rollback_valid_i   = 0;
      dut.s1_rollback_to_arch_i = 0;
    }
    dut.eval();
  }

  void CommitArch(int slice) {
    if (slice == 0) {
      dut.s0_arch_commit_i = 1;
      Tick();
      dut.s0_arch_commit_i = 0;
    } else {
      dut.s1_arch_commit_i = 1;
      Tick();
      dut.s1_arch_commit_i = 0;
    }
    dut.eval();
  }

  void FenceI(int slice) {
    if (slice == 0) {
      dut.s0_fence_i_i = 1;
      Tick();
      dut.s0_fence_i_i = 0;
    } else {
      dut.s1_fence_i_i = 1;
      Tick();
      dut.s1_fence_i_i = 0;
    }
    dut.eval();
  }

  uint8_t GetHwStackRat(int slice, uint32_t slot) const {
    if (slice == 0) {
      return static_cast<uint8_t>(GetBits64(dut.f_s0_stack_rat_o, slot * 6u, 6u));
    }
    return static_cast<uint8_t>(GetBits64(dut.f_s1_stack_rat_o, slot * 6u, 6u));
  }

  std::vector<EmittedUop> SampleSliceUops(int slice) {
    std::vector<EmittedUop> out;
    dut.eval();
    const uint8_t vmask = (slice == 0) ? dut.s0_emit_valid_o : dut.s1_emit_valid_o;
    for (uint32_t k = 0; k < SLICE_W; ++k) {
      if ((vmask >> k) & 1u) {
        EmittedUop u;
        if (slice == 0) {
          u.cls         = static_cast<uint8_t>(GetBits64(dut.s0_emit_class_o, k * 3u, 3u));
          u.dom         = static_cast<uint8_t>(GetBits64(dut.s0_emit_domain_o, k * 2u, 2u));
          u.rd          = static_cast<uint8_t>(GetBits64(dut.s0_emit_rd_o, k * 6u, 6u));
          u.rs1         = static_cast<uint8_t>(GetBits64(dut.s0_emit_rs1_o, k * 6u, 6u));
          u.rs2         = static_cast<uint8_t>(GetBits64(dut.s0_emit_rs2_o, k * 6u, 6u));
          u.rs3         = static_cast<uint8_t>(GetBits64(dut.s0_emit_rs3_o, k * 6u, 6u));
          u.imm         = GetBits64(dut.s0_emit_imm_o, k * 64u, 64u);
          u.pc          = GetBits64(dut.s0_emit_pc_o, k * 64u, 64u);
          u.op          = static_cast<uint8_t>(GetBits64(dut.s0_emit_op_o, k * 6u, 6u));
          u.mem_size    = static_cast<uint8_t>(GetBits64(dut.s0_emit_mem_size_o, k * 3u, 3u));
          u.aux_ctrl    = static_cast<uint8_t>(GetBits64(dut.s0_emit_aux_ctrl_o, k * 3u, 3u));
          u.use_imm     = ((dut.s0_emit_use_imm_o >> k) & 1u) != 0;
          u.is_amo      = ((dut.s0_emit_is_amo_o >> k) & 1u) != 0;
          u.amo_aq      = ((dut.s0_emit_amo_aq_o >> k) & 1u) != 0;
          u.amo_rl      = ((dut.s0_emit_amo_rl_o >> k) & 1u) != 0;
          u.ztso        = ((dut.s0_emit_ztso_o >> k) & 1u) != 0;
          u.is_linmem   = ((dut.s0_emit_is_linmem_o >> k) & 1u) != 0;
          u.bounds_ok   = ((dut.s0_emit_bounds_ok_o >> k) & 1u) != 0;
          u.macro_first = ((dut.s0_emit_macro_first_o >> k) & 1u) != 0;
          u.macro_last  = ((dut.s0_emit_macro_last_o >> k) & 1u) != 0;
          u.store_auth  = ((dut.s0_emit_store_auth_o >> k) & 1u) != 0;
        } else {
          u.cls         = static_cast<uint8_t>(GetBits64(dut.s1_emit_class_o, k * 3u, 3u));
          u.dom         = static_cast<uint8_t>(GetBits64(dut.s1_emit_domain_o, k * 2u, 2u));
          u.rd          = static_cast<uint8_t>(GetBits64(dut.s1_emit_rd_o, k * 6u, 6u));
          u.rs1         = static_cast<uint8_t>(GetBits64(dut.s1_emit_rs1_o, k * 6u, 6u));
          u.rs2         = static_cast<uint8_t>(GetBits64(dut.s1_emit_rs2_o, k * 6u, 6u));
          u.rs3         = static_cast<uint8_t>(GetBits64(dut.s1_emit_rs3_o, k * 6u, 6u));
          u.imm         = GetBits64(dut.s1_emit_imm_o, k * 64u, 64u);
          u.pc          = GetBits64(dut.s1_emit_pc_o, k * 64u, 64u);
          u.op          = static_cast<uint8_t>(GetBits64(dut.s1_emit_op_o, k * 6u, 6u));
          u.mem_size    = static_cast<uint8_t>(GetBits64(dut.s1_emit_mem_size_o, k * 3u, 3u));
          u.aux_ctrl    = static_cast<uint8_t>(GetBits64(dut.s1_emit_aux_ctrl_o, k * 3u, 3u));
          u.use_imm     = ((dut.s1_emit_use_imm_o >> k) & 1u) != 0;
          u.is_amo      = ((dut.s1_emit_is_amo_o >> k) & 1u) != 0;
          u.amo_aq      = ((dut.s1_emit_amo_aq_o >> k) & 1u) != 0;
          u.amo_rl      = ((dut.s1_emit_amo_rl_o >> k) & 1u) != 0;
          u.ztso        = ((dut.s1_emit_ztso_o >> k) & 1u) != 0;
          u.is_linmem   = ((dut.s1_emit_is_linmem_o >> k) & 1u) != 0;
          u.bounds_ok   = ((dut.s1_emit_bounds_ok_o >> k) & 1u) != 0;
          u.macro_first = ((dut.s1_emit_macro_first_o >> k) & 1u) != 0;
          u.macro_last  = ((dut.s1_emit_macro_last_o >> k) & 1u) != 0;
          u.store_auth  = ((dut.s1_emit_store_auth_o >> k) & 1u) != 0;
        }
        out.push_back(u);
      }
    }
    return out;
  }

  std::vector<EmittedUop> SampleFusedUops() {
    auto out = SampleSliceUops(0);
    auto hi  = SampleSliceUops(1);
    out.insert(out.end(), hi.begin(), hi.end());
    return out;
  }

  void LoadFetchWindow(int slice, size_t fn_i, const std::vector<uint8_t>& code,
                       size_t cur_pc, uint64_t dyn_lm_addr, bool force_flush) {
    const uint64_t virt_pc = 0x10000ULL + (static_cast<uint64_t>(fn_i) << 12) + cur_pc;
    const size_t avail     = std::min<size_t>(16, code.size() - cur_pc);
    if (slice == 0) {
      dut.s0_fetch_valid_i        = 1;
      dut.s0_fetch_pc_i           = virt_pc;
      dut.s0_fetch_phys_page_i    = 0x80000ULL + fn_i;
      dut.s0_fetch_bundle_flush_i = force_flush ? 1 : 0;
      dut.s0_fetch_linmem_addr_i  = dyn_lm_addr;
      ZeroVal(dut.s0_fetch_bytes_i);
      dut.s0_fetch_valid_bytes_i  = static_cast<uint8_t>(avail);
      for (size_t b = 0; b < avail; ++b) {
        SetBits64(dut.s0_fetch_bytes_i, static_cast<uint32_t>(b * 8u), 8u, code[cur_pc + b]);
      }
    } else {
      dut.s1_fetch_valid_i        = 1;
      dut.s1_fetch_pc_i           = virt_pc;
      dut.s1_fetch_phys_page_i    = 0x80000ULL + fn_i;
      dut.s1_fetch_bundle_flush_i = force_flush ? 1 : 0;
      dut.s1_fetch_linmem_addr_i  = dyn_lm_addr;
      ZeroVal(dut.s1_fetch_bytes_i);
      dut.s1_fetch_valid_bytes_i  = static_cast<uint8_t>(avail);
      for (size_t b = 0; b < avail; ++b) {
        SetBits64(dut.s1_fetch_bytes_i, static_cast<uint32_t>(b * 8u), 8u, code[cur_pc + b]);
      }
    }
  }
};

// =============================================================================
// Wasm Bytecode Structural Helpers (for fetch-window splitting & CF boundaries)
// =============================================================================
bool IsControlOpcode(const std::vector<uint8_t>& code, size_t pc) {
  if (pc >= code.size()) return false;
  const uint8_t op = code[pc];
  return (op == 0x02 || op == 0x03 || op == 0x04 || op == 0x05 ||
          op == 0x0B || op == 0x0C || op == 0x0D || op == 0x0F || op == 0x10);
}

bool IsLinmemOpcode(const std::vector<uint8_t>& code, size_t pc, int& pop_for_addr) {
  if (pc >= code.size()) return false;
  const uint8_t op = code[pc];
  if (op == 0x28 || op == 0x29 || op == 0x2A || op == 0x2B) { pop_for_addr = 1; return true; }
  if (op == 0x36 || op == 0x37 || op == 0x38 || op == 0x39) { pop_for_addr = 2; return true; }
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

size_t ReadUleb(const std::vector<uint8_t>& code, size_t pos, uint64_t& val) {
  val = 0;
  uint32_t shift = 0;
  while (pos < code.size()) {
    const uint8_t b = code[pos++];
    val |= static_cast<uint64_t>(b & 0x7Fu) << shift;
    if ((b & 0x80u) == 0) break;
    shift += 7u;
  }
  return pos;
}

size_t ReadSleb(const std::vector<uint8_t>& code, size_t pos, int64_t& val) {
  uint64_t res = 0;
  uint32_t shift = 0;
  uint8_t b = 0;
  while (pos < code.size()) {
    b = code[pos++];
    res |= static_cast<uint64_t>(b & 0x7Fu) << shift;
    shift += 7u;
    if ((b & 0x80u) == 0) break;
  }
  if (shift < 64u && (b & 0x40u)) {
    res |= (~0ULL) << shift;
  }
  val = static_cast<int64_t>(res);
  return pos;
}

struct WasmOpInfo {
  size_t len         = 1;
  bool   compact     = true;
  bool   force_break = false;
};

WasmOpInfo PeekWasmOp(const std::vector<uint8_t>& code, size_t pc) {
  WasmOpInfo info;
  if (pc >= code.size()) return info;
  const uint8_t op = code[pc];
  size_t p = pc + 1;
  uint64_t u = 0;
  int64_t  s = 0;

  if (op == 0x00 || op == 0x3F || op == 0x40) {
    info.force_break = true;
  } else if (op == 0x02 || op == 0x03 || op == 0x04) {
    p += 1;  // blocktype
  } else if (op == 0x0C || op == 0x0D || op == 0x10 ||
             op == 0x20 || op == 0x21 || op == 0x22) {
    p = ReadUleb(code, p, u);
  } else if (op >= 0x28 && op <= 0x3E) {
    p = ReadUleb(code, p, u);  // align
    p = ReadUleb(code, p, u);  // offset
  } else if (op == 0x41 || op == 0x42) {
    p = ReadSleb(code, p, s);
    if (s < -(1LL << 22) || s >= (1LL << 22)) info.compact = false;
  } else if (op == 0x43) {
    p += 4;
    info.compact = false;
  } else if (op == 0x44) {
    p += 8;
    info.compact = false;
  } else if (op == 0xFD) {
    p = ReadUleb(code, p, u);
    if (u == 0x00 || u == 0x0B) {
      uint64_t align_u = 0;
      uint64_t off_u   = 0;
      p = ReadUleb(code, p, align_u);  // align
      p = ReadUleb(code, p, off_u);    // offset
      // Multi-byte LEB128 0xFD memargs take Tier-3 ParseVM fallback which marks force_break
      if (align_u >= 128u || off_u >= 128u) info.force_break = true;
    } else if (u == 0x0C) {
      p += 16;
      info.compact = false;
    }
  } else if (op == 0xFE) {
    p = ReadUleb(code, p, u);
    p = ReadUleb(code, p, u);  // align
    p = ReadUleb(code, p, u);  // offset
  }
  info.len = p - pc;
  if (info.len > 8) info.compact = false;
  return info;
}

const wasm_bench_data::CfNode* FindCf(const wasm_bench_data::BenchFunc& fn, uint16_t pc) {
  for (const auto& n : fn.cf) {
    if (n.pc == pc) return &n;
  }
  return nullptr;
}

struct SavedCallFrame {
  size_t func_idx = 0;
  std::array<uint64_t, 16> saved_x{};
  std::array<uint64_t, 16> saved_f{};
  std::array<std::array<uint32_t, 4>, 16> saved_v{};
};

struct PodBenchStats {
  uint64_t total_cycles  = 0;
  uint64_t fe_cycles     = 0;
  uint64_t wasm_ops      = 0;
  uint64_t native_uops   = 0;
  uint64_t duc_hits      = 0;
  uint64_t duc_misses    = 0;
  uint64_t stack_folds   = 0;
  uint64_t result_u64    = 0;
  uint32_t peak_uops_cyc = 0;
};

// =============================================================================
// Single-Slice Runner (Split Mode: either Slice 1 or Slice 0 runs Wasm while
// the symmetric peer slice executes zero-stall Native RVA23 concurrently!)
// =============================================================================
PodBenchStats RunBenchmarkSplitSlice(PodHarness& h, int s, const wasm_bench_data::BenchCase& bc) {
  PodBenchStats st;
  PodOoOBackend ooo(SLICE_W);
  ooo.Reset(bc.init_mem);

  auto set_mode_key     = [&](uint8_t v)  { if (s == 0) h.dut.s0_mode_key_i = v; else h.dut.s1_mode_key_i = v; };
  auto set_fetch_valid  = [&](uint8_t v)  { if (s == 0) h.dut.s0_fetch_valid_i = v; else h.dut.s1_fetch_valid_i = v; };
  auto set_cs_valid     = [&](uint8_t v)  { if (s == 0) h.dut.s0_cstack_cmd_valid_i = v; else h.dut.s1_cstack_cmd_valid_i = v; };
  auto set_cs_op        = [&](uint8_t v)  { if (s == 0) h.dut.s0_cstack_cmd_op_i = v; else h.dut.s1_cstack_cmd_op_i = v; };
  auto set_cs_depth     = [&](uint8_t v)  { if (s == 0) h.dut.s0_cstack_cmd_depth_i = v; else h.dut.s1_cstack_cmd_depth_i = v; };
  auto set_cs_cond      = [&](uint8_t v)  { if (s == 0) h.dut.s0_cstack_cmd_cond_i = v; else h.dut.s1_cstack_cmd_cond_i = v; };
  auto set_cs_taken     = [&](uint8_t v)  { if (s == 0) h.dut.s0_cstack_cmd_taken_i = v; else h.dut.s1_cstack_cmd_taken_i = v; };
  auto set_cs_cont      = [&](uint64_t v) { if (s == 0) h.dut.s0_cstack_cmd_cont_pc_i = v; else h.dut.s1_cstack_cmd_cont_pc_i = v; };
  auto set_cs_end       = [&](uint64_t v) { if (s == 0) h.dut.s0_cstack_cmd_end_pc_i = v; else h.dut.s1_cstack_cmd_end_pc_i = v; };
  auto get_inflight     = [&]() -> bool     { return (s == 0) ? (h.dut.s0_macro_inflight_o != 0) : (h.dut.s1_macro_inflight_o != 0); };
  auto get_emit_valid   = [&]() -> uint32_t { return (s == 0) ? h.dut.s0_emit_valid_o : h.dut.s1_emit_valid_o; };
  auto get_oob_trap     = [&]() -> bool     { return (s == 0) ? (h.dut.s0_oob_trap_o != 0) : (h.dut.s1_oob_trap_o != 0); };
  auto get_cons_valid   = [&]() -> bool     { return (s == 0) ? (h.dut.s0_fetch_consumed_valid_o != 0) : (h.dut.s1_fetch_consumed_valid_o != 0); };
  auto get_cons_bytes   = [&]() -> uint8_t  { return (s == 0) ? h.dut.s0_fetch_consumed_bytes_o : h.dut.s1_fetch_consumed_bytes_o; };
  auto get_fetch_ready  = [&]() -> bool     { return (s == 0) ? (h.dut.s0_fetch_ready_o != 0) : (h.dut.s1_fetch_ready_o != 0); };
  auto get_sp_depth     = [&]() -> uint32_t { return (s == 0) ? h.dut.s0_sp_depth_o : h.dut.s1_sp_depth_o; };
  auto get_cs_br_valid  = [&]() -> bool     { return (s == 0) ? (h.dut.s0_cstack_br_valid_o != 0) : (h.dut.s1_cstack_br_valid_o != 0); };
  auto get_cs_br_target = [&]() -> uint64_t { return (s == 0) ? h.dut.s0_cstack_br_target_o : h.dut.s1_cstack_br_target_o; };
  const std::string tag = (s == 0) ? " [split-s0]" : " [split-s1]";

  set_mode_key(1);
  h.FenceI(s);
  h.FlushAndResetSlice(s);
  while ((s == 0 ? h.dut.s0_cstack_sp_o : h.dut.s1_cstack_sp_o) > 0) {
    set_cs_valid(1);
    set_cs_op(CFOP_POP_END);
    h.Tick();
    set_cs_valid(0);
  }
  h.CommitArch(s);

  for (size_t i = 0; i < bc.args.size(); ++i) ooo.xreg[8 + i] = bc.args[i];

  const uint32_t base_duc_hit   = (s == 0) ? h.dut.s0_o_duc_hit_ctr_o  : h.dut.s1_o_duc_hit_ctr_o;
  const uint32_t base_duc_miss  = (s == 0) ? h.dut.s0_o_duc_miss_ctr_o : h.dut.s1_o_duc_miss_ctr_o;
  const uint32_t base_guest_ops = (s == 0) ? h.dut.s0_o_guest_op_ctr_o : h.dut.s1_o_guest_op_ctr_o;
  const uint32_t base_emit_uops = (s == 0) ? h.dut.s0_o_emit_uop_ctr_o : h.dut.s1_o_emit_uop_ctr_o;
  const uint32_t base_folds     = (s == 0) ? h.dut.s0_o_fold_ctr_o     : h.dut.s1_o_fold_ctr_o;
  const uint64_t start_cyc      = h.cycles;

  size_t cur_fn_idx = 0;
  size_t pc = 0;
  std::vector<SavedCallFrame> sw_call_frames;
  bool done = false;

  auto drain_and_exec = [&]() {
    auto uops = h.SampleSliceUops(s);
    if (!uops.empty()) {
      st.peak_uops_cyc = std::max<uint32_t>(st.peak_uops_cyc, static_cast<uint32_t>(uops.size()));
      const uint64_t disp_c = h.cycles - start_cyc;
      for (const auto& u : uops) {
        if (u.is_linmem) h.Check(u.bounds_ok, std::string(bc.name) + tag + ": linmem bounds_ok");
        if (u.cls == UOP_STORE || u.is_amo || u.store_auth) {
          h.Check(u.macro_last, std::string(bc.name) + tag + ": side-effect on macro_last");
        }
        ooo.ExecUop(u, disp_c, /*add_rs1_base=*/true);
      }
    }
  };

  auto flush_pipe = [&]() {
    set_fetch_valid(0);
    for (int i = 0; i < 8; ++i) {
      drain_and_exec();
      if (!get_inflight() && get_emit_valid() == 0) break;
      h.Tick();
    }
    drain_and_exec();
  };

  uint64_t guard = 0;
  while (!done && guard < 120000) {
    ++guard;
    const auto& fn   = bc.funcs[cur_fn_idx];
    const auto& code = fn.code;
    if (pc >= code.size()) break;

    const bool is_cf = IsControlOpcode(code, pc);
    if (is_cf && (get_inflight() || get_emit_valid() != 0)) {
      flush_pipe();
    }

    h.LoadFetchWindow(s, cur_fn_idx, code, pc, 0, is_cf);
    h.dut.eval();

    bool consumed = false;
    uint8_t cbytes = 0;
    for (int wait = 0; wait < 32 && !consumed; ++wait) {
      drain_and_exec();
      h.dut.eval();
      h.Check(!get_oob_trap(), std::string(bc.name) + tag + ": unexpected OOB trap");
      if (get_cons_valid()) {
        consumed = true;
        cbytes   = get_cons_bytes();
      }
      const bool acc = get_fetch_ready();
      h.Tick();
      if (acc) set_fetch_valid(0);
    }
    h.Check(consumed && cbytes > 0, std::string(bc.name) + tag + ": consumed bytes");

    if (!is_cf) {
      pc += cbytes;
      continue;
    }

    EmittedUop br_uop{};
    bool saw_br_uop = false;
    set_fetch_valid(0);
    for (int i = 0; i < 8; ++i) {
      auto uops = h.SampleSliceUops(s);
      const uint64_t disp_c = h.cycles - start_cyc;
      for (const auto& u : uops) {
        ooo.ExecUop(u, disp_c, true);
        if (u.cls == UOP_BRANCH) { br_uop = u; saw_br_uop = true; }
      }
      if (!get_inflight() && get_emit_valid() == 0) break;
      h.Tick();
    }

    const uint8_t op = code[pc];
    const auto* cfn  = FindCf(fn, static_cast<uint16_t>(pc));
    if (op == 0x02 || op == 0x03) {
      set_cs_valid(1);
      set_cs_op((op == 0x03) ? CFOP_PUSH_LOOP : CFOP_PUSH_BLOCK);
      set_cs_cont(cfn->cont_pc);
      set_cs_end(static_cast<uint64_t>(cfn->end_pc));
      h.Tick();
      set_cs_valid(0);
      if (get_sp_depth() == 0) h.CommitArch(s);
      pc += cbytes;
    } else if (op == 0x04) {
      h.Check(cfn != nullptr && saw_br_uop, tag + " if CF node");
      const uint32_t cond = static_cast<uint32_t>(ooo.xreg[br_uop.rs1]);
      if (cond != 0) {
        set_cs_valid(1);
        set_cs_op(CFOP_PUSH_IF);
        set_cs_cont(cfn->cont_pc);
        set_cs_end(static_cast<uint64_t>(cfn->end_pc));
        h.Tick();
        set_cs_valid(0);
        if (get_sp_depth() == 0) h.CommitArch(s);
        pc += cbytes;
      } else if (cfn->else_pc >= 0) {
        set_cs_valid(1);
        set_cs_op(CFOP_PUSH_IF);
        set_cs_cont(static_cast<uint64_t>(cfn->else_pc));
        set_cs_end(static_cast<uint64_t>(cfn->end_pc));
        h.Tick();
        set_cs_valid(0);
        if (get_sp_depth() == 0) h.CommitArch(s);
        pc = static_cast<size_t>(cfn->else_pc);
      } else {
        pc = static_cast<size_t>(cfn->end_pc);
      }
    } else if (op == 0x05) {
      set_cs_valid(1);
      set_cs_op(CFOP_ELSE);
      h.dut.eval();
      pc = static_cast<size_t>(get_cs_br_target());
      h.Tick();
      set_cs_valid(0);
    } else if (op == 0x0B) {
      if (cfn != nullptr && cfn->kind == 6) {
        if (sw_call_frames.empty()) {
          done = true;
        } else {
          set_cs_valid(1);
          set_cs_op(CFOP_CALL_RET);
          set_cs_cond(1);
          h.dut.eval();
          const size_t ret_pc = static_cast<size_t>(get_cs_br_target());
          h.Tick();
          set_cs_valid(0);
          set_cs_cond(0);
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
        set_cs_valid(1);
        set_cs_op(CFOP_POP_END);
        h.Tick();
        set_cs_valid(0);
        pc += cbytes;
      }
    } else if (op == 0x0C || op == 0x0D) {
      h.Check(saw_br_uop, tag + " br/br_if emitted UOP_BRANCH");
      const bool is_cond = (op == 0x0D);
      const bool taken   = !is_cond || (static_cast<uint32_t>(ooo.xreg[br_uop.rs1]) != 0);
      set_cs_valid(1);
      set_cs_op(CFOP_BRANCH);
      set_cs_depth(static_cast<uint8_t>(br_uop.imm & 0x1Fu));
      set_cs_cond(is_cond ? 1 : 0);
      set_cs_taken(taken ? 1 : 0);
      h.dut.eval();
      const bool do_br = get_cs_br_valid();
      const size_t tgt = static_cast<size_t>(get_cs_br_target());
      h.Tick();
      set_cs_valid(0);
      set_cs_cond(0);
      set_cs_taken(0);
      pc = do_br ? tgt : (pc + cbytes);
    } else if (op == 0x10) {
      h.Check(saw_br_uop, tag + " call emitted UOP_BRANCH");
      const size_t callee_idx = static_cast<size_t>(br_uop.imm);
      const uint8_t nparams   = bc.funcs[callee_idx].num_params;
      const uint32_t sp       = get_sp_depth();
      std::vector<uint64_t> arg_vals(nparams);
      for (uint8_t p = 0; p < nparams; ++p) {
        arg_vals[p] = ooo.xreg[h.GetHwStackRat(s, sp - nparams + p)];
      }
      SavedCallFrame fr;
      fr.func_idx = cur_fn_idx;
      for (size_t r = 0; r < 16; ++r) {
        fr.saved_x[r] = ooo.xreg[8 + r];
        fr.saved_f[r] = ooo.freg[8 + r];
        fr.saved_v[r] = ooo.vreg[8 + r];
      }
      sw_call_frames.push_back(fr);
      h.FlushAndResetSlice(s);
      set_cs_valid(1);
      set_cs_op(CFOP_CALL_RET);
      set_cs_cond(0);
      set_cs_cont(pc + cbytes);
      set_cs_end(0);
      h.Tick();
      set_cs_valid(0);
      for (uint8_t p = 0; p < nparams; ++p) ooo.xreg[8 + p] = arg_vals[p];
      cur_fn_idx = callee_idx;
      pc = 0;
    } else if (op == 0x0F) {
      done = true;
    }
  }

  flush_pipe();

  const uint32_t final_sp = get_sp_depth();
  if (final_sp >= 1) {
    const uint8_t res_reg = h.GetHwStackRat(s, final_sp - 1);
    const bool is_fp = (std::string(bc.name) == "wasm_fp_polybench");
    st.result_u64 = is_fp ? ooo.freg[res_reg] : static_cast<uint32_t>(ooo.xreg[res_reg]);
  }
  h.Check(st.result_u64 == bc.expected_res_u64, std::string(bc.name) + tag + ": bit-exact result");
  for (const auto& mc : bc.mem_checks) {
    h.Check(ooo.Load32(kLinmemBase + mc.offset) == mc.val, std::string(bc.name) + tag + ": linmem word");
  }

  st.fe_cycles    = h.cycles - start_cyc;
  st.total_cycles = std::max(st.fe_cycles, ooo.max_retire_cyc);
  st.duc_hits     = ((s == 0) ? h.dut.s0_o_duc_hit_ctr_o  : h.dut.s1_o_duc_hit_ctr_o)  - base_duc_hit;
  st.duc_misses   = ((s == 0) ? h.dut.s0_o_duc_miss_ctr_o : h.dut.s1_o_duc_miss_ctr_o) - base_duc_miss;
  st.wasm_ops     = ((s == 0) ? h.dut.s0_o_guest_op_ctr_o : h.dut.s1_o_guest_op_ctr_o) - base_guest_ops;
  st.native_uops  = ((s == 0) ? h.dut.s0_o_emit_uop_ctr_o : h.dut.s1_o_emit_uop_ctr_o) - base_emit_uops;
  st.stack_folds  = ((s == 0) ? h.dut.s0_o_fold_ctr_o     : h.dut.s1_o_fold_ctr_o)     - base_folds;
  h.Check(st.wasm_ops == bc.ref_wasm_ops, std::string(bc.name) + tag + ": exact Wasm op count");
  return st;
}

// =============================================================================
// Fused Parallel Dual-Slice Runner (`1+1` W2 Pod / `2+2` W4 Pod)
// =============================================================================
PodBenchStats RunBenchmarkFused(PodHarness& h, const wasm_bench_data::BenchCase& bc) {
  PodBenchStats st;
  PodOoOBackend ooo(POD_W);
  ooo.Reset(bc.init_mem);

  h.dut.s0_mode_key_i = 1;
  h.FenceI(0);  // In Fused Mode, s0_fence_i broadcasts to BOTH slices' DuCs!
  h.FlushAndResetSlice(0);
  h.CommitArch(0);

  for (size_t i = 0; i < bc.args.size(); ++i) ooo.xreg[8 + i] = bc.args[i];

  const uint32_t base_s0_hit    = h.dut.s0_o_duc_hit_ctr_o;
  const uint32_t base_s0_miss   = h.dut.s0_o_duc_miss_ctr_o;
  const uint32_t base_s1_hit    = h.dut.s1_o_duc_hit_ctr_o;
  const uint32_t base_s1_miss   = h.dut.s1_o_duc_miss_ctr_o;
  const uint32_t base_guest_ops = h.dut.s0_o_guest_op_ctr_o;
  const uint32_t base_emit_uops = h.dut.s0_o_emit_uop_ctr_o;
  const uint32_t base_folds     = h.dut.s0_o_fold_ctr_o;
  const uint64_t start_cyc      = h.cycles;

  size_t cur_fn_idx = 0;
  size_t pc = 0;
  std::vector<SavedCallFrame> sw_call_frames;
  bool done = false;

  auto drain_and_exec = [&]() {
    auto uops = h.SampleFusedUops();
    if (!uops.empty()) {
      st.peak_uops_cyc = std::max<uint32_t>(st.peak_uops_cyc, static_cast<uint32_t>(uops.size()));
      const uint64_t disp_c = h.cycles - start_cyc;
      for (const auto& u : uops) {
        if (u.is_linmem) h.Check(u.bounds_ok, std::string(bc.name) + " [fused]: linmem bounds_ok");
        if (u.cls == UOP_STORE || u.is_amo || u.store_auth) {
          h.Check(u.macro_last, std::string(bc.name) + " [fused]: side-effect on macro_last");
        }
        ooo.ExecUop(u, disp_c, /*add_rs1_base=*/true);
      }
    }
  };

  auto flush_pipe = [&]() {
    h.dut.s0_fetch_valid_i  = 0;
    h.dut.s1_fetch_valid_i  = 0;
    h.dut.fused_pair_mode_i = 0;
    for (int i = 0; i < 10; ++i) {
      drain_and_exec();
      if (!h.dut.pod_macro_inflight_o && h.dut.pod_emit_valid_o == 0) break;
      h.Tick();
    }
    drain_and_exec();
  };

  // Partition up to SLICE_W non-CF ops for one slice's DuC entry (respecting compact bounds)
  auto collect_group = [](const std::vector<uint8_t>& code, size_t start_pc,
                          std::vector<size_t>& op_pcs, size_t& end_pc) {
    op_pcs.clear();
    size_t p = start_pc;
    size_t total_len = 0;
    while (op_pcs.size() < SLICE_W && p < code.size() && !IsControlOpcode(code, p)) {
      const WasmOpInfo inf = PeekWasmOp(code, p);
      if (!op_pcs.empty() && (!inf.compact || (total_len + inf.len) > 24)) break;
      op_pcs.push_back(p);
      total_len += inf.len;
      p += inf.len;
      if (!inf.compact || inf.force_break) break;
    }
    end_pc = p;
  };

  uint64_t guard = 0;
  while (!done && guard < 120000) {
    ++guard;
    const auto& fn   = bc.funcs[cur_fn_idx];
    const auto& code = fn.code;
    if (pc >= code.size()) break;

    const bool is_cf = IsControlOpcode(code, pc);
    if (!is_cf) {
      std::vector<size_t> g0_pcs;
      std::vector<size_t> g1_pcs;
      size_t pc_mid = pc;
      size_t pc_end = pc;
      collect_group(code, pc, g0_pcs, pc_mid);
      collect_group(code, pc_mid, g1_pcs, pc_end);

      size_t idx0 = 0;
      size_t idx1 = 0;
      const bool paired = !g1_pcs.empty();
      bool s0_req_active = false;
      bool s1_req_active = false;

      // Stream Group 0 on u_slice0 and Group 1 on u_slice1 IN PARALLEL!
      for (int wait = 0; wait < 64 && (idx0 < g0_pcs.size() || idx1 < g1_pcs.size()); ++wait) {
        if (!s0_req_active && idx0 < g0_pcs.size()) {
          h.LoadFetchWindow(0, cur_fn_idx, code, g0_pcs[idx0], 0, (idx0 + 1 == g0_pcs.size()));
          s0_req_active = true;
        } else if (!s0_req_active) {
          h.dut.s0_fetch_valid_i = 0;
        }
        if (!s1_req_active && idx1 < g1_pcs.size()) {
          h.LoadFetchWindow(1, cur_fn_idx, code, g1_pcs[idx1], 0, (idx1 + 1 == g1_pcs.size()));
          s1_req_active = true;
        } else if (!s1_req_active) {
          h.dut.s1_fetch_valid_i = 0;
        }
        h.dut.fused_pair_mode_i = paired ? 1 : 0;

        drain_and_exec();
        h.dut.eval();
        h.Check(!h.dut.s0_oob_trap_o && !h.dut.s0_trap_valid_o,
                std::string(bc.name) + " [fused]: unexpected trap");

        const bool s0_cons = (h.dut.s0_fetch_consumed_valid_o != 0);
        const bool s1_cons = (h.dut.s1_fetch_consumed_valid_o != 0);
        const uint8_t s0_cops = h.dut.s0_fetch_consumed_ops_o;
        const uint8_t s1_cops = h.dut.s1_fetch_consumed_ops_o;
        const bool s0_acc = (h.dut.s0_fetch_ready_o != 0);
        const bool s1_acc = (h.dut.s1_fetch_ready_o != 0);

        h.Tick();

        if (s0_acc) {
          h.dut.s0_fetch_valid_i = 0;
        }
        if (s1_acc) {
          h.dut.s1_fetch_valid_i = 0;
        }
        if (s0_cons) {
          idx0 += s0_cops;
          s0_req_active = false;
        }
        if (s1_cons) {
          idx1 += s1_cops;
          s1_req_active = false;
        }
      }
      h.dut.s0_fetch_valid_i = 0;
      h.dut.s1_fetch_valid_i = 0;
      h.Check(idx0 == g0_pcs.size() && idx1 == g1_pcs.size(),
              std::string(bc.name) + " [fused]: paired groups fully consumed");
      pc = pc_end;
      continue;
    }

    // Structured control flow: drain fused pipeline then execute CF on Slice 0!
    if (h.dut.pod_macro_inflight_o || h.dut.pod_emit_valid_o != 0) {
      flush_pipe();
    }

    h.dut.s1_fetch_valid_i  = 0;
    h.dut.fused_pair_mode_i = 0;
    h.LoadFetchWindow(0, cur_fn_idx, code, pc, 0, true);
    h.dut.eval();

    bool consumed = false;
    uint8_t cbytes = 0;
    for (int wait = 0; wait < 32 && !consumed; ++wait) {
      drain_and_exec();
      h.dut.eval();
      if (h.dut.s0_fetch_consumed_valid_o) {
        consumed = true;
        cbytes   = h.dut.s0_fetch_consumed_bytes_o;
      }
      const bool acc = (h.dut.s0_fetch_ready_o != 0);
      h.Tick();
      if (acc) h.dut.s0_fetch_valid_i = 0;
    }
    h.Check(consumed && cbytes > 0, std::string(bc.name) + " [fused]: CF consumed");

    EmittedUop br_uop{};
    bool saw_br_uop = false;
    h.dut.s0_fetch_valid_i = 0;
    for (int i = 0; i < 10; ++i) {
      auto uops = h.SampleFusedUops();
      const uint64_t disp_c = h.cycles - start_cyc;
      for (const auto& u : uops) {
        ooo.ExecUop(u, disp_c, true);
        if (u.cls == UOP_BRANCH) { br_uop = u; saw_br_uop = true; }
      }
      if (!h.dut.pod_macro_inflight_o && h.dut.pod_emit_valid_o == 0) break;
      h.Tick();
    }

    const uint8_t op = code[pc];
    const auto* cfn  = FindCf(fn, static_cast<uint16_t>(pc));
    if (op == 0x02 || op == 0x03) {
      h.dut.s0_cstack_cmd_valid_i   = 1;
      h.dut.s0_cstack_cmd_op_i      = (op == 0x03) ? CFOP_PUSH_LOOP : CFOP_PUSH_BLOCK;
      h.dut.s0_cstack_cmd_cont_pc_i = cfn->cont_pc;
      h.dut.s0_cstack_cmd_end_pc_i  = static_cast<uint64_t>(cfn->end_pc);
      h.Tick();
      h.dut.s0_cstack_cmd_valid_i   = 0;
      if (h.dut.s0_sp_depth_o == 0) h.CommitArch(0);
      pc += cbytes;
    } else if (op == 0x04) {
      h.Check(cfn != nullptr && saw_br_uop, "[fused] if CF node");
      const uint32_t cond = static_cast<uint32_t>(ooo.xreg[br_uop.rs1]);
      if (cond != 0) {
        h.dut.s0_cstack_cmd_valid_i   = 1;
        h.dut.s0_cstack_cmd_op_i      = CFOP_PUSH_IF;
        h.dut.s0_cstack_cmd_cont_pc_i = cfn->cont_pc;
        h.dut.s0_cstack_cmd_end_pc_i  = static_cast<uint64_t>(cfn->end_pc);
        h.Tick();
        h.dut.s0_cstack_cmd_valid_i   = 0;
        if (h.dut.s0_sp_depth_o == 0) h.CommitArch(0);
        pc += cbytes;
      } else if (cfn->else_pc >= 0) {
        h.dut.s0_cstack_cmd_valid_i   = 1;
        h.dut.s0_cstack_cmd_op_i      = CFOP_PUSH_IF;
        h.dut.s0_cstack_cmd_cont_pc_i = static_cast<uint64_t>(cfn->else_pc);
        h.dut.s0_cstack_cmd_end_pc_i  = static_cast<uint64_t>(cfn->end_pc);
        h.Tick();
        h.dut.s0_cstack_cmd_valid_i   = 0;
        if (h.dut.s0_sp_depth_o == 0) h.CommitArch(0);
        pc = static_cast<size_t>(cfn->else_pc);
      } else {
        pc = static_cast<size_t>(cfn->end_pc);
      }
    } else if (op == 0x05) {
      h.dut.s0_cstack_cmd_valid_i = 1;
      h.dut.s0_cstack_cmd_op_i    = CFOP_ELSE;
      h.dut.eval();
      pc = static_cast<size_t>(h.dut.s0_cstack_br_target_o);
      h.Tick();
      h.dut.s0_cstack_cmd_valid_i = 0;
    } else if (op == 0x0B) {
      if (cfn != nullptr && cfn->kind == 6) {
        if (sw_call_frames.empty()) {
          done = true;
        } else {
          h.dut.s0_cstack_cmd_valid_i = 1;
          h.dut.s0_cstack_cmd_op_i    = CFOP_CALL_RET;
          h.dut.s0_cstack_cmd_cond_i  = 1;
          h.dut.eval();
          const size_t ret_pc = static_cast<size_t>(h.dut.s0_cstack_br_target_o);
          h.Tick();
          h.dut.s0_cstack_cmd_valid_i = 0;
          h.dut.s0_cstack_cmd_cond_i  = 0;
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
        h.dut.s0_cstack_cmd_valid_i = 1;
        h.dut.s0_cstack_cmd_op_i    = CFOP_POP_END;
        h.Tick();
        h.dut.s0_cstack_cmd_valid_i = 0;
        pc += cbytes;
      }
    } else if (op == 0x0C || op == 0x0D) {
      h.Check(saw_br_uop, "[fused] br/br_if emitted UOP_BRANCH");
      const bool is_cond = (op == 0x0D);
      const bool taken   = !is_cond || (static_cast<uint32_t>(ooo.xreg[br_uop.rs1]) != 0);
      h.dut.s0_cstack_cmd_valid_i = 1;
      h.dut.s0_cstack_cmd_op_i    = CFOP_BRANCH;
      h.dut.s0_cstack_cmd_depth_i = static_cast<uint8_t>(br_uop.imm & 0x1Fu);
      h.dut.s0_cstack_cmd_cond_i  = is_cond ? 1 : 0;
      h.dut.s0_cstack_cmd_taken_i = taken ? 1 : 0;
      h.dut.eval();
      const bool do_br = (h.dut.s0_cstack_br_valid_o != 0);
      const size_t tgt = static_cast<size_t>(h.dut.s0_cstack_br_target_o);
      h.Tick();
      h.dut.s0_cstack_cmd_valid_i = 0;
      h.dut.s0_cstack_cmd_cond_i  = 0;
      h.dut.s0_cstack_cmd_taken_i = 0;
      pc = do_br ? tgt : (pc + cbytes);
    } else if (op == 0x10) {
      h.Check(saw_br_uop, "[fused] call emitted UOP_BRANCH");
      const size_t callee_idx = static_cast<size_t>(br_uop.imm);
      const uint8_t nparams   = bc.funcs[callee_idx].num_params;
      const uint32_t sp       = h.dut.s0_sp_depth_o;
      std::vector<uint64_t> arg_vals(nparams);
      for (uint8_t p = 0; p < nparams; ++p) {
        arg_vals[p] = ooo.xreg[h.GetHwStackRat(0, sp - nparams + p)];
      }
      SavedCallFrame fr;
      fr.func_idx = cur_fn_idx;
      for (size_t r = 0; r < 16; ++r) {
        fr.saved_x[r] = ooo.xreg[8 + r];
        fr.saved_f[r] = ooo.freg[8 + r];
        fr.saved_v[r] = ooo.vreg[8 + r];
      }
      sw_call_frames.push_back(fr);
      h.FlushAndResetSlice(0);
      h.dut.s0_cstack_cmd_valid_i   = 1;
      h.dut.s0_cstack_cmd_op_i      = CFOP_CALL_RET;
      h.dut.s0_cstack_cmd_cond_i    = 0;
      h.dut.s0_cstack_cmd_cont_pc_i = pc + cbytes;
      h.dut.s0_cstack_cmd_end_pc_i  = 0;
      h.Tick();
      h.dut.s0_cstack_cmd_valid_i   = 0;
      for (uint8_t p = 0; p < nparams; ++p) ooo.xreg[8 + p] = arg_vals[p];
      cur_fn_idx = callee_idx;
      pc = 0;
    } else if (op == 0x0F) {
      done = true;
    }
  }

  flush_pipe();

  const uint32_t final_sp = h.dut.s0_sp_depth_o;
  if (final_sp >= 1) {
    const uint8_t res_reg = h.GetHwStackRat(0, final_sp - 1);
    const bool is_fp = (std::string(bc.name) == "wasm_fp_polybench");
    st.result_u64 = is_fp ? ooo.freg[res_reg] : static_cast<uint32_t>(ooo.xreg[res_reg]);
  }
  h.Check(st.result_u64 == bc.expected_res_u64, std::string(bc.name) + " [fused]: bit-exact result");
  for (const auto& mc : bc.mem_checks) {
    h.Check(ooo.Load32(kLinmemBase + mc.offset) == mc.val, std::string(bc.name) + " [fused]: linmem word");
  }

  st.fe_cycles    = h.cycles - start_cyc;
  st.total_cycles = std::max(st.fe_cycles, ooo.max_retire_cyc);
  st.duc_hits     = (h.dut.s0_o_duc_hit_ctr_o  - base_s0_hit) +
                    (h.dut.s1_o_duc_hit_ctr_o  - base_s1_hit);
  st.duc_misses   = (h.dut.s0_o_duc_miss_ctr_o - base_s0_miss) +
                    (h.dut.s1_o_duc_miss_ctr_o - base_s1_miss);
  st.wasm_ops     = h.dut.s0_o_guest_op_ctr_o - base_guest_ops;
  st.native_uops  = h.dut.s0_o_emit_uop_ctr_o - base_emit_uops;
  st.stack_folds  = h.dut.s0_o_fold_ctr_o     - base_folds;
  h.Check(st.wasm_ops == bc.ref_wasm_ops, std::string(bc.name) + " [fused]: exact Wasm op count");
  return st;
}

// =============================================================================
// Split-Mode Intentional OOB Attack Runner (either Slice 1 or Slice 0 while
// the symmetric peer slice executes zero-stall Native RVA23 concurrently!)
// =============================================================================
bool VerifySliceOobAttackWhilePeerRunsRt(PodHarness& h,
                                         int s,
                                         const std::vector<uint8_t>& code,
                                         const std::string& label) {
  PodOoOBackend ooo(SLICE_W);
  ooo.Reset({});
  auto set_mode_key    = [&](uint8_t v) { if (s == 0) h.dut.s0_mode_key_i = v; else h.dut.s1_mode_key_i = v; };
  auto set_fetch_valid = [&](uint8_t v) { if (s == 0) h.dut.s0_fetch_valid_i = v; else h.dut.s1_fetch_valid_i = v; };
  auto get_inflight    = [&]() -> bool     { return (s == 0) ? (h.dut.s0_macro_inflight_o != 0) : (h.dut.s1_macro_inflight_o != 0); };
  auto get_emit_valid  = [&]() -> uint32_t { return (s == 0) ? h.dut.s0_emit_valid_o : h.dut.s1_emit_valid_o; };
  auto get_sp_depth    = [&]() -> uint32_t { return (s == 0) ? h.dut.s0_sp_depth_o : h.dut.s1_sp_depth_o; };
  auto get_oob_trap    = [&]() -> bool     { return (s == 0) ? (h.dut.s0_oob_trap_o != 0) : (h.dut.s1_oob_trap_o != 0); };
  auto get_trap_code   = [&]() -> uint8_t  { return (s == 0) ? h.dut.s0_trap_code_o : h.dut.s1_trap_code_o; };
  auto get_peer_trap   = [&]() -> bool     { return (s == 0) ? (h.dut.s1_trap_valid_o || h.dut.s1_oob_trap_o)
                                                             : (h.dut.s0_trap_valid_o || h.dut.s0_oob_trap_o); };
  auto get_cons_valid  = [&]() -> bool     { return (s == 0) ? (h.dut.s0_fetch_consumed_valid_o != 0) : (h.dut.s1_fetch_consumed_valid_o != 0); };
  auto get_cons_bytes  = [&]() -> uint8_t  { return (s == 0) ? h.dut.s0_fetch_consumed_bytes_o : h.dut.s1_fetch_consumed_bytes_o; };
  auto get_fetch_ready = [&]() -> bool     { return (s == 0) ? (h.dut.s0_fetch_ready_o != 0) : (h.dut.s1_fetch_ready_o != 0); };
  auto get_oob_ctr     = [&]() -> uint32_t { return (s == 0) ? h.dut.s0_o_oob_trap_ctr_o : h.dut.s1_o_oob_trap_ctr_o; };

  set_mode_key(1);
  h.FenceI(s);
  h.FlushAndResetSlice(s);
  h.CommitArch(s);
  const uint32_t oob_before = get_oob_ctr();

  size_t pc = 0;
  bool trapped = false;
  for (int step = 0; step < 20 && pc < code.size() && !trapped; ++step) {
    int lm_pops = 0;
    const bool is_lm = IsLinmemOpcode(code, pc, lm_pops);
    uint64_t dyn_addr = 0;
    if (is_lm) {
      set_fetch_valid(0);
      for (int i = 0; i < 8; ++i) {
        for (const auto& u : h.SampleSliceUops(s)) ooo.ExecUop(u, static_cast<uint64_t>(i));
        if (!get_inflight() && get_emit_valid() == 0) break;
        h.Tick();
      }
      const uint32_t sp = get_sp_depth();
      if (sp >= static_cast<uint32_t>(lm_pops)) {
        dyn_addr = static_cast<uint32_t>(ooo.xreg[h.GetHwStackRat(s, sp - static_cast<uint32_t>(lm_pops))]);
      }
    }

    h.LoadFetchWindow(s, 0x20, code, pc, dyn_addr, true);
    h.dut.eval();

    bool consumed = false;
    uint8_t cbytes = 0;
    for (int wait = 0; wait < 24 && !consumed; ++wait) {
      h.dut.eval();
      if (get_oob_trap()) {
        h.Check(get_trap_code() == FAULT_LINMEM_OOB, label + ": trap_code==FAULT_LINMEM_OOB");
        h.Check(get_emit_valid() == 0, label + ": ZERO emitted uops on OOB trap");
        h.Check(!get_peer_trap(), label + ": ZERO trap bleed to native peer slice");
        h.Tick();
        trapped = true;
        break;
      }
      for (const auto& u : h.SampleSliceUops(s)) ooo.ExecUop(u, static_cast<uint64_t>(wait));
      if (get_cons_valid()) {
        consumed = true;
        cbytes   = get_cons_bytes();
      }
      const bool acc = get_fetch_ready();
      h.Tick();
      if (acc) set_fetch_valid(0);
    }
    pc += cbytes;
  }

  set_fetch_valid(0);
  for (int i = 0; i < 8 && !trapped; ++i) {
    h.dut.eval();
    if (get_oob_trap()) {
      h.Check(get_trap_code() == FAULT_LINMEM_OOB, label + ": trap_code==FAULT_LINMEM_OOB");
      h.Check(get_emit_valid() == 0, label + ": ZERO emitted uops on OOB trap");
      h.Check(!get_peer_trap(), label + ": ZERO trap bleed to native peer slice");
      h.Tick();
      trapped = true;
      break;
    }
    h.Tick();
  }

  const uint32_t oob_after = get_oob_ctr();
  h.Check(trapped && (oob_after == oob_before + 1), label + ": OOB trapped cleanly");
  bool mem_clean = true;
  for (uint8_t b : ooo.linmem) {
    if (b != 0) { mem_clean = false; break; }
  }
  h.Check(mem_clean, label + ": 0 bytes leaked into linear memory");
  return trapped && mem_clean;
}

// =============================================================================
// Live SPLIT -> FUSE -> SPLIT Mode Switch, Fused Native Bypass & Fused Group-1 OOB
// =============================================================================
void VerifyModeTransitionsAndFusedChecks(PodHarness& h) {
  h.rt_s0.active = false;
  h.dut.s0_native_valid_i = 0;
  h.dut.s1_native_valid_i = 0;

  // Push speculative Stack-RAT & C-Stack state onto Slice 1 in Split Mode
  h.dut.s1_mode_key_i = 1;
  h.FlushAndResetSlice(1);
  // Drain any residual architectural C-Stack frames from prior benchmark cleanly to 0
  while (h.dut.s1_cstack_sp_o > 0) {
    h.dut.s1_cstack_cmd_valid_i = 1;
    h.dut.s1_cstack_cmd_op_i    = CFOP_POP_END;
    h.Tick();
    h.dut.s1_cstack_cmd_valid_i = 0;
  }
  h.CommitArch(1);  // arch_sp = 0, cstack_arch_sp = 0

  h.dut.s1_cstack_cmd_valid_i   = 1;
  h.dut.s1_cstack_cmd_op_i      = CFOP_PUSH_BLOCK;
  h.dut.s1_cstack_cmd_cont_pc_i = 0x100;
  h.dut.s1_cstack_cmd_end_pc_i  = 0x200;
  h.Tick();
  h.dut.s1_cstack_cmd_valid_i   = 0;
  h.Check(h.dut.s1_cstack_sp_o == 1, "Pre-FUSE: Slice 1 speculative C-Stack depth==1");

  // Push one speculative Wasm i32.const 42 onto Slice 1 Stack-RAT
  const std::vector<uint8_t> push42 = {0x41, 0x2A};  // i32.const 42
  h.LoadFetchWindow(1, 0x30, push42, 0, 0, true);
  for (int i = 0; i < 12; ++i) {
    const bool acc = (h.dut.s1_fetch_ready_o != 0);
    h.Tick();
    if (acc) h.dut.s1_fetch_valid_i = 0;
    if (h.dut.s1_sp_depth_o == 1) break;
  }
  h.Check(h.dut.s1_sp_depth_o == 1, "Pre-FUSE: Slice 1 speculative Stack-RAT depth==1");

  // 1. SPLIT -> FUSE: must quiesce & flush speculative Stack-RAT + C-Stack!
  h.TransitionToFused();
  h.Check(h.dut.s1_sp_depth_o == 0 && h.dut.s1_cstack_sp_o == 0,
          "SPLIT->FUSE quiesce flushed Slice 1 speculative Stack-RAT & C-Stack to 0");

  // 2. Fused Native RVA23 0-cycle bypass (POD_W = 2W for W2 Pod, 4W for W4 Pod)
  h.dut.s0_mode_key_i     = 0;
  h.dut.s0_out_ready_i    = 1;
  h.dut.s1_out_ready_i    = 1;
  h.dut.s0_native_valid_i = static_cast<uint8_t>((1u << SLICE_W) - 1u);
  h.dut.s1_native_valid_i = static_cast<uint8_t>((1u << SLICE_W) - 1u);
  for (uint32_t k = 0; k < SLICE_W; ++k) {
    SetBits64(h.dut.s0_native_pc_i, k * 64u, 64u, 0x50000000ULL + k * 4ULL);
    SetBits64(h.dut.s0_native_insn_i, k * 32u, 32u, 0x00100093u + k);
    SetBits64(h.dut.s1_native_pc_i, k * 64u, 64u, 0x50000000ULL + (SLICE_W + k) * 4ULL);
    SetBits64(h.dut.s1_native_insn_i, k * 32u, 32u, 0x00200113u + k);
  }
  h.dut.eval();
  const uint8_t pod_mask = static_cast<uint8_t>((1u << POD_W) - 1u);
  h.Check(h.dut.pod_native_out_valid_o == pod_mask &&
          h.dut.s0_native_ready_o == 1 && h.dut.s1_native_ready_o == 1 &&
          h.dut.pod_emit_valid_o == 0 && h.dut.pod_ztso_en_o == 0,
          "Fused Native RVA23 bypasses full POD_W instructions at 0-cycle overhead");
  h.dut.s0_native_valid_i = 0;
  h.dut.s1_native_valid_i = 0;

  // 3. Fused Wasm mode: verify bounds context forwarding + stack-delta + Group-1 OOB trap!
  h.dut.s0_mode_key_i = 1;
  h.dut.eval();
  h.Check(h.dut.fused_linmem_en_o == 1 &&
          h.dut.fused_linmem_base_o == kLinmemBase &&
          h.dut.fused_linmem_limit_o == kLinmemLimit &&
          h.dut.s1_linmem_limit_o == kLinmemLimit &&
          h.dut.pod_ztso_en_o == 1 && h.dut.s1_ztso_en_o == 1,
          "Fused Wasm forwards Slice 0 LinMem bounds context & locksteps Ztso");

  // Push 2 operands on stack (`i32.const 0`, `i32.const 7`) via Slice 0 + Slice 1 in parallel,
  // then inject an intentional OOB `i32.store offset=0` with `s1_fetch_linmem_addr_i = 0x10000`
  // on Group 1 (Slice 1) paired with a valid `nop` on Group 0 (Slice 0)!
  const std::vector<uint8_t> g0_c0 = {0x41, 0x00};        // i32.const 0
  const std::vector<uint8_t> g1_c7 = {0x41, 0x07};        // i32.const 7
  h.LoadFetchWindow(0, 0x31, g0_c0, 0, 0, true);
  h.LoadFetchWindow(1, 0x31, g1_c7, 0, 0, true);
  h.dut.fused_pair_mode_i = 1;
  bool s0_done = false, s1_done = false;
  bool saw_sp_delta = false;
  for (int i = 0; i < 16; ++i) {
    h.dut.eval();
    if (h.dut.fused_sp_delta_o == 1 && h.dut.fused_s1_sp_base_o == 1) saw_sp_delta = true;
    const bool a0 = (h.dut.s0_fetch_ready_o != 0);
    const bool a1 = (h.dut.s1_fetch_ready_o != 0);
    const bool c0 = (h.dut.s0_fetch_consumed_valid_o != 0);
    const bool c1 = (h.dut.s1_fetch_consumed_valid_o != 0);
    h.Tick();
    if (a0) h.dut.s0_fetch_valid_i = 0;
    if (a1) h.dut.s1_fetch_valid_i = 0;
    if (c0) s0_done = true;
    if (c1) s1_done = true;
    if (s0_done && s1_done && !h.dut.pod_macro_inflight_o) break;
  }
  h.Check(saw_sp_delta, "Fused mode exposed exact Group-0 sp_delta==1 -> Group-1 sp_base==1");
  h.Check(h.dut.s0_sp_depth_o == 2, "Fused paired push updated coherent Stack-RAT sp_depth==2");

  // Now pair Group 0 = nop (0x01) with Group 1 = OOB i32.store (0x36 0x02 0x00 @ addr 0x10000)
  const std::vector<uint8_t> g0_nop = {0x01};
  const std::vector<uint8_t> g1_oob = {0x36, 0x02, 0x00};
  h.LoadFetchWindow(0, 0x32, g0_nop, 0, 0, true);
  h.LoadFetchWindow(1, 0x32, g1_oob, 0, 0x10000ULL, true);
  h.dut.fused_pair_mode_i = 1;
  bool fused_oob_trapped = false;
  for (int i = 0; i < 16; ++i) {
    h.dut.eval();
    if (h.dut.s0_oob_trap_o) {
      h.Check(h.dut.s0_trap_code_o == FAULT_LINMEM_OOB, "Fused Group-1 OOB code==24");
      h.Check(h.dut.pod_emit_valid_o == 0, "Fused Group-1 OOB emits 0 uops across BOTH slices");
      fused_oob_trapped = true;
      h.Tick();
      break;
    }
    const bool a0 = (h.dut.s0_fetch_ready_o != 0);
    const bool a1 = (h.dut.s1_fetch_ready_o != 0);
    h.Tick();
    if (a0) h.dut.s0_fetch_valid_i = 0;
    if (a1) h.dut.s1_fetch_valid_i = 0;
  }
  h.Check(fused_oob_trapped, "Fused Group-1 OOB memory attack trapped by Slice 0 66b bounds guard");

  // 4. FUSE -> SPLIT: verify clean quiesce & Stack-RAT flush back to Split Mode!
  h.TransitionToSplit();
  h.Check(h.dut.s0_sp_depth_o == 0 && h.dut.s1_sp_depth_o == 0,
          "FUSE->SPLIT quiesce flushed fused speculative Stack-RAT cleanly to 0");
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  PodHarness h;
  h.Reset();

  const char* pod_name = (SLICE_W == 1) ? "W2 Pod (1+1 <-> 2W)" : "W4 Pod (2+2 <-> 4W)";
  std::printf("=================================================================================================================\n");
  std::printf(" MosaicRV Wave 15B-2: Symmetric Chimera v2 Split/Merge Pod Frontend (`mosaic_chimera_pod_fe` -- %s)\n", pod_name);
  std::printf(" Pack: wasm_core_v1 (hash=0x%08x, R01=0 hardcoded ISA) | Per-Slice DuC=64 (128 total)\n",
              wasm_bench_data::kPackHash);
  std::printf("=================================================================================================================\n");

  // Load dynamic wasm_core_v1 pack independently into Slice 0 and Slice 1 in Split Mode
  h.dut.s0_mode_key_i = 1;
  h.LoadWasmCoreV1Pack(0);
  h.dut.s0_mode_key_i = 0;  // Switch Slice 0 to hard real-time native RVA23!
  h.LoadWasmCoreV1Pack(1);

  const auto& benches = wasm_bench_data::GetBenchmarks();

  // ---------------------------------------------------------------------------
  // Phase 1: SPLIT CONCURRENCY TEST
  //   Slice 0 = Hard Real-Time Native RVA23 (`mode_key=0`, 0-cycle bypass)
  //   Slice 1 = Isolated Hardware Wasm Micro-Container (`mode_key=1`, 66b guard)
  // ---------------------------------------------------------------------------
  h.rt_s0 = NativeRtMonitor{};
  h.rt_s0.active = true;

  std::vector<PodBenchStats> split_stats;
  int split_oob_trapped = 0;
  for (const auto& bc : benches) {
    split_stats.push_back(RunBenchmarkSplitSlice(h, 1, bc));
    if (bc.has_oob_attacks) {
      if (VerifySliceOobAttackWhilePeerRunsRt(h, 1, bc.oob_high_code, "split-s1/oob_high")) ++split_oob_trapped;
      if (VerifySliceOobAttackWhilePeerRunsRt(h, 1, bc.oob_wrap_code, "split-s1/oob_wrap32")) ++split_oob_trapped;
    }
  }
  // Also inject explicit Slice 1 rollback & flush storm while Slice 0 runs native RVA23
  for (int i = 0; i < 8; ++i) {
    h.FlushAndResetSlice(1);
  }
  h.rt_s0.active = false;
  h.dut.s0_native_valid_i = 0;

  h.Check(split_oob_trapped == 2, "Split Mode: 2/2 Slice 1 OOB attacks trapped");
  h.Check(h.rt_s0.stall_cycles == 0 && h.rt_s0.corrupt_count == 0,
          "Split Mode: Slice 0 RT native RVA23 had 0 stalls & 0 corruption");
  h.Check(h.rt_s0.total_insns == h.rt_s0.active_cycles * SLICE_W,
          "Split Mode: Slice 0 sustained exact SLICE_W native insns/cycle");

  std::printf("\n[Phase 1: SPLIT Concurrency] Slice 0 Native RVA23 (%uW) || Slice 1 Isolated Wasm (%uW + 66b Guard):\n",
              SLICE_W, SLICE_W);
  std::printf("  * Slice 0 RT Native RVA23 : %llu insns in %llu cycles (%.2f insns/cyc, stalls=%llu, corrupt=%llu)\n",
              static_cast<unsigned long long>(h.rt_s0.total_insns),
              static_cast<unsigned long long>(h.rt_s0.active_cycles),
              static_cast<double>(h.rt_s0.total_insns) / static_cast<double>(h.rt_s0.active_cycles),
              static_cast<unsigned long long>(h.rt_s0.stall_cycles),
              static_cast<unsigned long long>(h.rt_s0.corrupt_count));
  std::printf("  * Slice 1 Isolated Wasm   : 5/5 bit-exact + %d/2 OOB attacks trapped (0 bytes leaked to mem or Slice 0)\n",
              split_oob_trapped);

  // ---------------------------------------------------------------------------
  // Phase 2: LIVE SPLIT -> FUSE -> SPLIT QUIESCE & STACK-DELTA VERIFICATION
  // ---------------------------------------------------------------------------
  VerifyModeTransitionsAndFusedChecks(h);
  std::printf("\n[Phase 2: SPLIT <-> FUSE Quiesce] Clean quiesce flush, %uW fused native bypass, sp_delta & Group-1 OOB PASS\n",
              POD_W);

  // ---------------------------------------------------------------------------
  // Phase 3: FUSED BIT-EXACT WASM BENCHMARKS (`5/5`) & REAL THROUGHPUT SCALING
  // ---------------------------------------------------------------------------
  h.TransitionToFused();
  std::vector<PodBenchStats> fused_stats;
  for (const auto& bc : benches) {
    fused_stats.push_back(RunBenchmarkFused(h, bc));
  }

  // ---------------------------------------------------------------------------
  // Phase 4: LIVE SYMMETRIC ROLE SWAP ACROSS FUSE -> QUIESCE_SPL -> SPLIT
  //   Slice 0 = Isolated Hardware Wasm Micro-Container (`mode_key=1`, 66b guard)
  //   Slice 1 = Hard Real-Time Native RVA23 (`mode_key=0`, 0-cycle bypass)
  //   Proves true symmetric swappable RV <-> Chimera roles WITHOUT reset!
  // ---------------------------------------------------------------------------
  h.TransitionToSplit();
  h.dut.s1_mode_key_i = 0;  // Swap Slice 1 -> Native RVA23
  h.dut.s0_mode_key_i = 1;  // Swap Slice 0 -> Isolated Hardware Wasm
  h.rt_s1 = NativeRtMonitor{};
  h.rt_s1.next_pc = 0x20000000ULL;
  h.rt_s1.active = true;

  int swap_oob_trapped = 0;
  for (const auto& bc : benches) {
    (void)RunBenchmarkSplitSlice(h, 0, bc);
    if (bc.has_oob_attacks) {
      if (VerifySliceOobAttackWhilePeerRunsRt(h, 0, bc.oob_high_code, "split-s0/oob_high")) ++swap_oob_trapped;
      if (VerifySliceOobAttackWhilePeerRunsRt(h, 0, bc.oob_wrap_code, "split-s0/oob_wrap32")) ++swap_oob_trapped;
    }
  }
  for (int i = 0; i < 8; ++i) {
    h.FlushAndResetSlice(0);
  }
  h.rt_s1.active = false;
  h.dut.s1_native_valid_i = 0;

  h.Check(swap_oob_trapped == 2, "Swapped Split Mode: 2/2 Slice 0 OOB attacks trapped");
  h.Check(h.rt_s1.stall_cycles == 0 && h.rt_s1.corrupt_count == 0,
          "Swapped Split Mode: Slice 1 RT native RVA23 had 0 stalls & 0 corruption");
  h.Check(h.rt_s1.total_insns == h.rt_s1.active_cycles * SLICE_W,
          "Swapped Split Mode: Slice 1 sustained exact SLICE_W native insns/cycle");

  std::printf("\n[Phase 4: LIVE ROLE SWAP (FUSE->QUIESCE->SPLIT)] Slice 0 Isolated Wasm (%uW) || Slice 1 Native RVA23 (%uW):\n",
              SLICE_W, SLICE_W);
  std::printf("  * Slice 1 RT Native RVA23 : %llu insns in %llu cycles (%.2f insns/cyc, stalls=%llu, corrupt=%llu)\n",
              static_cast<unsigned long long>(h.rt_s1.total_insns),
              static_cast<unsigned long long>(h.rt_s1.active_cycles),
              static_cast<double>(h.rt_s1.total_insns) / static_cast<double>(h.rt_s1.active_cycles),
              static_cast<unsigned long long>(h.rt_s1.stall_cycles),
              static_cast<unsigned long long>(h.rt_s1.corrupt_count));
  std::printf("  * Slice 0 Isolated Wasm   : 5/5 bit-exact + %d/2 OOB attacks trapped (0 bytes leaked to mem or Slice 1)\n",
              swap_oob_trapped);

  std::printf("\n[Phase 3: %s Wasm Throughput — Single-Slice (%uW) vs Fused (%u+%u = %uW)]\n",
              pod_name, SLICE_W, SLICE_W, SLICE_W, POD_W);
  std::printf("%-22s | %8s %8s %8s | %8s %8s | %6s %6s %7s | %8s\n",
              "Benchmark", "SplitCyc", "FusedCyc", "Speedup",
              "SplitFE", "FusedFE", "uOp/WO", "PeakU", "DuCHit%", "BitExact");
  std::printf("-----------------------+--------------------------+-------------------+-----------------------+---------\n");

  double geo_tot_sp = 1.0;
  double geo_fe_sp  = 1.0;
  for (size_t i = 0; i < benches.size(); ++i) {
    const auto& s = split_stats[i];
    const auto& f = fused_stats[i];
    const double tot_sp = static_cast<double>(s.total_cycles) / static_cast<double>(f.total_cycles);
    const double fe_sp  = static_cast<double>(s.fe_cycles) / static_cast<double>(f.fe_cycles);
    const double u_wo   = static_cast<double>(f.native_uops) / static_cast<double>(f.wasm_ops);
    const uint64_t dtot = f.duc_hits + f.duc_misses;
    const double dhit   = dtot ? (100.0 * static_cast<double>(f.duc_hits) / static_cast<double>(dtot)) : 0.0;
    geo_tot_sp *= tot_sp;
    geo_fe_sp  *= fe_sp;

    std::printf("%-22s | %8llu %8llu %7.2fx | %8llu %8llu | %6.3f %6u %6.1f%% | %8s\n",
                benches[i].name,
                static_cast<unsigned long long>(s.total_cycles),
                static_cast<unsigned long long>(f.total_cycles),
                tot_sp,
                static_cast<unsigned long long>(s.fe_cycles),
                static_cast<unsigned long long>(f.fe_cycles),
                u_wo, f.peak_uops_cyc, dhit, "PASS");
  }
  const double inv_n = 1.0 / static_cast<double>(benches.size());
  std::printf("-----------------------+--------------------------+-------------------+-----------------------+---------\n");
  std::printf("%-22s | %8s %8s %7.2fx | %8s %8s | %6s %6s %7s | %8s\n",
              "GEOMEAN (5/5)", "-", "-", std::pow(geo_tot_sp, inv_n),
              "-", "-", "-", "-", "-",
              (h.errors == 0 ? "5/5 PASS" : "FAIL"));
  std::printf("  (Frontend-only geomean speedup: %.2fx)\n", std::pow(geo_fe_sp, inv_n));

  if (h.errors == 0 && split_oob_trapped == 2 && swap_oob_trapped == 2) {
    std::printf("\nRESULT: PASS (%s: Split S0-RT/S1-Wasm + Live Swapped S0-Wasm/S1-RT 0-stall, 2/2+2/2+1 OOB trapped, 5/5 Split & 5/5 Fused bit-exact)\n",
                pod_name);
    return 0;
  }
  std::fprintf(stderr, "\nRESULT: FAIL (%s: errors=%d, split_oob=%d, swap_oob=%d)\n",
               pod_name, h.errors, split_oob_trapped, swap_oob_trapped);
  return 1;
}
