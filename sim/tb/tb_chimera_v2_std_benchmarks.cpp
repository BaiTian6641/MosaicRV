// SPDX-License-Identifier: Apache-2.0
// MosaicRV Wave 16B: Live Verilator End-to-End Execution of Standard W3C
// LLVM-Compiled EEMBC CoreMark 1.0 (`coremark_w3c.wasm`) & Dhrystone 2.2
// (`dhrystone_w3c.wasm`) on `Vmosaic_chimera_v2_fe` (`LOCAL_DEPTH=24`).
//
// Strictly R01-compliant:
//   * Dynamically loads signed `tools/chimera/packs/wasm_core_v1.json` via
//     STAGE -> CFG writes -> VALIDATE -> ACTIVATE -> ENTER (zero hardcoded opcodes in RTL).
//   * Feeds the EXACT SAME standard W3C `.wasm` binaries validated on Node.js V8
//     and executed on Millillion/wasmetal (`Vwasmetal_core`) & compiled RV64 SW interpreter.
//   * Verifies 100% bit-exact signatures matching tests/benchmarks/golden_spike.json:
//       - CoreMark 1.0 (ITERATIONS=1, seeds 0,0,0x66): 0xe9f5e7141fd78e3a
//       - Dhrystone 2.2 (NUMBER_OF_RUNS=200):          0x6b705f33111484ff
//   * Supports configurable target backend widths matching the synthesized RTL:
//       - CHIMERA_TIER_W4    (EMIT_W=4, 256-DuC, 4 ALU / 1 MD / 2 LSU)
//       - CHIMERA_TIER_W2POD (EMIT_W=2,  64-DuC, 2 ALU / 1 MD / 1 LSU)

#include <verilated.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <vector>

#include "Vmosaic_chimera_v2_fe.h"
#include "wasm_std_chimera_data.h"

#ifndef CHIMERA_EMIT_W
#define CHIMERA_EMIT_W 4
#endif
#ifndef CHIMERA_ALU_PORTS
#define CHIMERA_ALU_PORTS 4
#endif
#ifndef CHIMERA_LSU_PORTS
#define CHIMERA_LSU_PORTS 2
#endif
#ifndef CHIMERA_TIER_NAME
#define CHIMERA_TIER_NAME "W4-Chimera-MPU"
#endif

namespace {

constexpr uint32_t EMIT_W           = CHIMERA_EMIT_W;
constexpr uint64_t kLinmemBase      = 0x80000000ULL;
constexpr uint64_t kLinmemLimit     = 65536ULL;
constexpr uint64_t kMarkerAddr      = kLinmemBase + 0x4000ULL;
constexpr uint64_t kGlobal0Addr     = kLinmemBase + 0x4020ULL;
constexpr uint32_t kMarkerStart     = 0x54494D31u;
constexpr uint32_t kMarkerStop      = 0x54494D32u;
constexpr uint32_t kHwCapsFull      = 0x000FFF00u | 0xFFu;
constexpr uint64_t kExpectedCmSig   = 0xE9F5E7141FD78E3AULL;
constexpr uint64_t kExpectedDhSig   = 0x6B705F33111484FFULL;

constexpr uint8_t UOP_ALU    = 0;
constexpr uint8_t UOP_BRANCH = 1;
constexpr uint8_t UOP_MULDIV = 2;
constexpr uint8_t UOP_LOAD   = 3;
constexpr uint8_t UOP_STORE  = 4;
constexpr uint8_t UOP_SYSTEM = 5;

constexpr uint8_t MSZ_1B  = 0;
constexpr uint8_t MSZ_2B  = 1;
constexpr uint8_t MSZ_4B  = 2;
constexpr uint8_t MSZ_8B  = 3;

// Native RVA23 ALU opcodes (matching tools/chimera/wasm_benchmarks.py)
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

// MulDiv ops
constexpr uint8_t MD_MUL  = 0;
constexpr uint8_t MD_DIV  = 4;
constexpr uint8_t MD_DIVU = 5;
constexpr uint8_t MD_REM  = 6;
constexpr uint8_t MD_REMU = 7;

// Hardware C-Stack commands
constexpr uint8_t CFOP_NONE       = 0;
constexpr uint8_t CFOP_PUSH_BLOCK = 1;
constexpr uint8_t CFOP_PUSH_LOOP  = 2;
constexpr uint8_t CFOP_PUSH_IF    = 3;
constexpr uint8_t CFOP_ELSE       = 4;
constexpr uint8_t CFOP_POP_END    = 5;
constexpr uint8_t CFOP_BRANCH     = 6;
constexpr uint8_t CFOP_CALL_RET   = 7;

// Pack controller commands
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
constexpr uint8_t PACK_ACTIVE   = 3;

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
  bool     use_imm     = false;
  bool     is_linmem   = false;
  bool     bounds_ok   = false;
  bool     macro_first = false;
  bool     macro_last  = false;
  bool     store_auth  = false;
  bool     op_flag0    = false;
  bool     op_flag1    = false;
  bool     ztso        = false;
};

template <size_t N>
uint64_t GetBits64(const VlWide<N>& w, uint32_t bit_lsb, uint32_t width) {
  uint64_t res = 0;
  for (uint32_t i = 0; i < width; ++i) {
    const uint32_t b = bit_lsb + i;
    if ((w[b >> 5] >> (b & 31u)) & 1u) res |= (1ULL << i);
  }
  return res;
}

template <size_t N>
void SetBits64(VlWide<N>& w, uint32_t bit_lsb, uint32_t width, uint64_t val) {
  for (uint32_t i = 0; i < width; ++i) {
    const uint32_t b = bit_lsb + i;
    if ((val >> i) & 1ULL) w[b >> 5] |= (1u << (b & 31u));
    else                   w[b >> 5] &= ~(1u << (b & 31u));
  }
}

uint32_t GetBits32Scalar(uint32_t val, uint32_t bit_lsb, uint32_t width) {
  const uint32_t mask = (width == 32u) ? 0xFFFFFFFFu : ((1u << width) - 1u);
  return (val >> bit_lsb) & mask;
}

// Extract field from either scalar (EMIT_W=2, e.g., <=32b/64b) or VlWide
template <typename T>
uint64_t GetField64(const T& v, uint32_t bit_lsb, uint32_t width) {
  if constexpr (std::is_integral_v<T>) {
    const uint64_t mask = (width == 64u) ? ~0ULL : ((1ULL << width) - 1ULL);
    return (static_cast<uint64_t>(v) >> bit_lsb) & mask;
  } else {
    return GetBits64(v, bit_lsb, width);
  }
}

struct Backend {
  std::array<uint64_t, 64> xreg{};
  std::array<uint64_t, 64> x_rdy{};
  std::vector<uint8_t> linmem;
  uint64_t mem_store_rdy = 0;
  uint64_t max_retire_cyc = 0;
  uint64_t total_uops = 0;

  // Compact ring-buffer port utilization (O(1), zero map overhead over 1M+ uops!)
  static constexpr size_t kPortRing = 4096;
  std::array<uint64_t, kPortRing> alu_tag{}, lsu_tag{}, md_tag{};
  std::array<uint8_t,  kPortRing> alu_cnt{}, lsu_cnt{}, md_cnt{};

  bool saw_marker_start = false;
  bool saw_marker_stop  = false;
  uint64_t marker_start_ret_cyc = 0;
  uint64_t marker_stop_ret_cyc  = 0;

  void Reset(const std::vector<uint8_t>& init_mem, uint32_t global0_init) {
    xreg.fill(0);
    x_rdy.fill(0);
    linmem = init_mem;
    if (linmem.size() < kLinmemLimit) linmem.resize(kLinmemLimit, 0);
    // Write initial global 0 (__stack_pointer) into global backing slot 0x4020
    std::memcpy(&linmem[0x4020], &global0_init, 4);
    mem_store_rdy = 0;
    max_retire_cyc = 0;
    total_uops = 0;
    alu_tag.fill(~0ULL); lsu_tag.fill(~0ULL); md_tag.fill(~0ULL);
    alu_cnt.fill(0);     lsu_cnt.fill(0);     md_cnt.fill(0);
    saw_marker_start = false;
    saw_marker_stop  = false;
    marker_start_ret_cyc = 0;
    marker_stop_ret_cyc  = 0;
  }

  uint64_t AllocPort(std::array<uint64_t, kPortRing>& tag,
                     std::array<uint8_t,  kPortRing>& cnt,
                     uint64_t earliest, uint8_t cap) {
    uint64_t t = earliest;
    for (;;) {
      const size_t idx = static_cast<size_t>(t & (kPortRing - 1));
      if (tag[idx] != t) {
        tag[idx] = t;
        cnt[idx] = 1;
        return t;
      }
      if (cnt[idx] < cap) {
        cnt[idx]++;
        return t;
      }
      ++t;
    }
  }

  uint8_t  Load8 (uint64_t ea) const { return linmem[ea - kLinmemBase]; }
  uint16_t Load16(uint64_t ea) const { uint16_t v = 0; std::memcpy(&v, &linmem[ea - kLinmemBase], 2); return v; }
  uint32_t Load32(uint64_t ea) const { uint32_t v = 0; std::memcpy(&v, &linmem[ea - kLinmemBase], 4); return v; }
  uint64_t Load64(uint64_t ea) const { uint64_t v = 0; std::memcpy(&v, &linmem[ea - kLinmemBase], 8); return v; }
  void Store8 (uint64_t ea, uint8_t  v) { linmem[ea - kLinmemBase] = v; }
  void Store16(uint64_t ea, uint16_t v) { std::memcpy(&linmem[ea - kLinmemBase], &v, 2); }
  void Store32(uint64_t ea, uint32_t v) { std::memcpy(&linmem[ea - kLinmemBase], &v, 4); }
  void Store64(uint64_t ea, uint64_t v) { std::memcpy(&linmem[ea - kLinmemBase], &v, 8); }

  void AccountTiming(const EmittedUop& u, uint64_t disp_c) {
    ++total_uops;
    uint64_t src_rdy = disp_c;
    auto dep_x = [&](uint8_t r) { if (r != 0) src_rdy = std::max(src_rdy, x_rdy[r]); };
    uint64_t issue_c = src_rdy;
    uint64_t comp_c  = src_rdy + 1;

    if (u.cls == UOP_ALU || u.cls == UOP_BRANCH) {
      dep_x(u.rs1);
      if (!u.use_imm) dep_x(u.rs2);
      issue_c = AllocPort(alu_tag, alu_cnt, src_rdy, CHIMERA_ALU_PORTS);
      comp_c  = issue_c + 1;
      if (u.cls == UOP_ALU && u.rd != 0) x_rdy[u.rd] = comp_c;
    } else if (u.cls == UOP_MULDIV) {
      dep_x(u.rs1);
      dep_x(u.rs2);
      issue_c = AllocPort(md_tag, md_cnt, src_rdy, 1);
      const uint64_t lat = (u.op == MD_MUL) ? 3ULL : 12ULL;  // W4-STD mul=3c, SRT div/rem=12c
      comp_c  = issue_c + lat;
      if (u.rd != 0) x_rdy[u.rd] = comp_c;
    } else if (u.cls == UOP_LOAD) {
      dep_x(u.rs1);
      if (u.ztso) src_rdy = std::max(src_rdy, mem_store_rdy);
      issue_c = AllocPort(lsu_tag, lsu_cnt, src_rdy, CHIMERA_LSU_PORTS);
      comp_c  = issue_c + 2;  // Tile-L0 / L1D hit latency
      if (u.rd != 0) x_rdy[u.rd] = comp_c;
    } else if (u.cls == UOP_STORE) {
      dep_x(u.rs1);
      if (!u.op_flag0) dep_x(u.rs2);
      issue_c = AllocPort(lsu_tag, lsu_cnt, src_rdy, CHIMERA_LSU_PORTS);
      comp_c  = issue_c + 1;
      mem_store_rdy = std::max(mem_store_rdy, comp_c);
    }
    max_retire_cyc = std::max(max_retire_cyc, comp_c + 1);
  }

  void ExecUop(const EmittedUop& u, uint64_t disp_c, bool& hit_start_marker, bool& hit_stop_marker) {
    AccountTiming(u, disp_c);
    xreg[0] = 0;

    auto eff_ea = [&](bool is_global_store) -> uint64_t {
      if (is_global_store) return u.imm;
      const uint64_t static_off = u.imm - kLinmemBase;
      const uint64_t dyn_base   = static_cast<uint32_t>(xreg[u.rs1]);
      return kLinmemBase + dyn_base + static_off;
    };

    if (u.cls == UOP_ALU) {
      const uint64_t a = xreg[u.rs1];
      const uint64_t b = u.use_imm ? u.imm : xreg[u.rs2];
      const uint32_t a32 = static_cast<uint32_t>(a);
      const uint32_t b32 = static_cast<uint32_t>(b);
      const int32_t  s32a = static_cast<int32_t>(a32);
      const int32_t  s32b = static_cast<int32_t>(b32);
      const int64_t  s64a = static_cast<int64_t>(a);
      const int64_t  s64b = static_cast<int64_t>(b);
      uint64_t res = 0;

      switch (u.op) {
        case ALU_ADD:       res = a + b; break;
        case ALU_SUB:       res = a - b; break;
        case ALU_SLL:       res = a << (b & 63u); break;
        case ALU_SLT:       res = (u.op_flag0 ? (s32a < s32b) : (s64a < s64b)) ? 1ULL : 0ULL; break;
        case ALU_SLTU:      res = (u.op_flag0 ? (a32 < b32) : (a < b)) ? 1ULL : 0ULL; break;
        case ALU_XOR:       res = u.op_flag0 ? static_cast<uint64_t>(a32 ^ b32) : (a ^ b); break;
        case ALU_SRL:       res = a >> (b & 63u); break;
        case ALU_SRA:       res = static_cast<uint64_t>(s64a >> (b & 63u)); break;
        case ALU_OR:        res = u.op_flag0 ? static_cast<uint64_t>(a32 | b32) : (a | b); break;
        case ALU_AND:       res = u.op_flag0 ? static_cast<uint64_t>(a32 & b32) : (a & b); break;
        case ALU_ADDW:      res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32 + b32))); break;
        case ALU_SUBW:      res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32 - b32))); break;
        case ALU_SLLW:      res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32 << (b32 & 31u)))); break;
        case ALU_SRLW:      res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32 >> (b32 & 31u)))); break;
        case ALU_SRAW:      res = static_cast<uint64_t>(static_cast<int64_t>(s32a >> (b32 & 31u))); break;
        case ALU_PASSB:     res = b; break;
        case ALU_CZERO_EQZ: res = (static_cast<uint32_t>(b) == 0u) ? 0ULL : a; break;
        case ALU_CZERO_NEZ: res = (static_cast<uint32_t>(b) != 0u) ? 0ULL : a; break;
        case ALU_ZEXT_W:    res = static_cast<uint64_t>(a32); break;
        case ALU_SEQZ:      res = (u.op_flag0 ? (a32 == 0u) : (a == 0ULL)) ? 1ULL : 0ULL; break;
        case ALU_SEQ:       res = (u.op_flag0 ? (a32 == b32) : (a == b)) ? 1ULL : 0ULL; break;
        case ALU_SNE:       res = (u.op_flag0 ? (a32 != b32) : (a != b)) ? 1ULL : 0ULL; break;
        case ALU_SGT:       res = (u.op_flag0 ? (s32a > s32b) : (s64a > s64b)) ? 1ULL : 0ULL; break;
        case ALU_SGTU:      res = (u.op_flag0 ? (a32 > b32) : (a > b)) ? 1ULL : 0ULL; break;
        case ALU_SLE:       res = (u.op_flag0 ? (s32a <= s32b) : (s64a <= s64b)) ? 1ULL : 0ULL; break;
        case ALU_SLEU:      res = (u.op_flag0 ? (a32 <= b32) : (a <= b)) ? 1ULL : 0ULL; break;
        case ALU_SGE:       res = (u.op_flag0 ? (s32a >= s32b) : (s64a >= s64b)) ? 1ULL : 0ULL; break;
        case ALU_SGEU:      res = (u.op_flag0 ? (a32 >= b32) : (a >= b)) ? 1ULL : 0ULL; break;
        default:
          std::fprintf(stderr, "FATAL: unhandled ALU op %u\n", unsigned(u.op));
          std::exit(2);
      }
      if (u.rd != 0) xreg[u.rd] = res;
    } else if (u.cls == UOP_MULDIV) {
      const uint64_t a = xreg[u.rs1];
      const uint64_t b = xreg[u.rs2];
      const uint32_t a32 = static_cast<uint32_t>(a);
      const uint32_t b32 = static_cast<uint32_t>(b);
      uint64_t res = 0;
      if (u.op == MD_MUL) {
        res = u.op_flag0 ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32 * b32)))
                         : (a * b);
      } else if (u.op == MD_DIV) {
        res = u.op_flag0 ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32) / static_cast<int32_t>(b32)))
                         : static_cast<uint64_t>(static_cast<int64_t>(a) / static_cast<int64_t>(b));
      } else if (u.op == MD_DIVU) {
        res = u.op_flag0 ? static_cast<uint64_t>(a32 / b32) : (a / b);
      } else if (u.op == MD_REM) {
        res = u.op_flag0 ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a32) % static_cast<int32_t>(b32)))
                         : static_cast<uint64_t>(static_cast<int64_t>(a) % static_cast<int64_t>(b));
      } else if (u.op == MD_REMU) {
        res = u.op_flag0 ? static_cast<uint64_t>(a32 % b32) : (a % b);
      }
      if (u.rd != 0) xreg[u.rd] = res;
    } else if (u.cls == UOP_LOAD) {
      const uint64_t ea = eff_ea(/*is_global_store=*/false);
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
    } else if (u.cls == UOP_STORE) {
      const bool is_gset = u.op_flag0;
      const uint64_t ea = eff_ea(is_gset);
      const uint64_t sval = is_gset ? xreg[u.rs1] : xreg[u.rs2];
      switch (u.mem_size) {
        case MSZ_1B: Store8 (ea, static_cast<uint8_t >(sval)); break;
        case MSZ_2B: Store16(ea, static_cast<uint16_t>(sval)); break;
        case MSZ_4B: Store32(ea, static_cast<uint32_t>(sval)); break;
        case MSZ_8B:
        default:     Store64(ea, sval); break;
      }
      if (ea == kMarkerAddr) {
        const uint32_t mv = static_cast<uint32_t>(sval);
        if (mv == kMarkerStart) {
          saw_marker_start = true;
          marker_start_ret_cyc = max_retire_cyc;
          hit_start_marker = true;
        } else if (mv == kMarkerStop) {
          saw_marker_stop = true;
          marker_stop_ret_cyc = max_retire_cyc;
          hit_stop_marker = true;
        }
      }
    }
    xreg[0] = 0;
  }
};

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
      if (errors >= 10) std::exit(1);
    }
  }

  void ClearInputs() {
    dut.clk_i = 0;
    dut.rst_n_i = 1;
    dut.mode_key_i = 1;
    dut.hw_caps_i = kHwCapsFull;
    dut.flush_i = 0;
    dut.out_ready_i = 1;
    dut.native_valid_i = 0;
    for (size_t i = 0; i < (sizeof(dut.native_pc_i) / sizeof(uint32_t)); ++i) {
      reinterpret_cast<uint32_t*>(&dut.native_pc_i)[i] = 0;
    }
    for (size_t i = 0; i < (sizeof(dut.native_insn_i) / sizeof(uint32_t)); ++i) {
      reinterpret_cast<uint32_t*>(&dut.native_insn_i)[i] = 0;
    }
    dut.cfg_valid_i = 0;
    dut.cfg_op_i = 0;
    dut.cfg_idx_i = 0;
    dut.cfg_subword_i = 0;
    dut.cfg_data_i = 0;
    dut.xcmd_valid_i = 0;
    dut.xcmd_op_i = 0;
    dut.xcmd_arg_i = 0;
    dut.linmem_cfg_we_i = 0;
    dut.linmem_cfg_en_i = 0;
    dut.linmem_base_i = 0;
    dut.linmem_limit_i = 0;
    dut.fence_i_i = 0;
    dut.coh_inv_valid_i = 0;
    dut.coh_inv_addr_i = 0;
    dut.ckpt_save_i = 0;
    dut.ckpt_save_id_i = 0;
    dut.arch_commit_i = 0;
    dut.rollback_valid_i = 0;
    dut.rollback_to_arch_i = 0;
    dut.rollback_ckpt_id_i = 0;
    dut.fetch_valid_i = 0;
    dut.fetch_pc_i = 0;
    for (size_t i = 0; i < 4; ++i) dut.fetch_bytes_i[i] = 0;
    dut.fetch_valid_bytes_i = 0;
    dut.fetch_asid_i = 1;
    dut.fetch_phys_page_i = 0x80000ULL;
    dut.fetch_code_gen_i = 1;
    dut.fetch_exec_perm_ok_i = 1;
    dut.fetch_bundle_flush_i = 0;
    dut.fetch_linmem_addr_i = 0;
    dut.cstack_cmd_valid_i = 0;
    dut.cstack_cmd_op_i = CFOP_NONE;
    dut.cstack_cmd_depth_i = 0;
    dut.cstack_cmd_cond_i = 0;
    dut.cstack_cmd_taken_i = 0;
    dut.cstack_cmd_arity_i = 0;
    dut.cstack_cmd_cont_pc_i = 0;
    dut.cstack_cmd_end_pc_i = 0;
  }

  void Tick() {
    dut.clk_i = 0; dut.eval();
    dut.clk_i = 1; dut.eval();
    dut.clk_i = 0; dut.eval();
    ++cycles;
  }

  void Reset() {
    ClearInputs();
    dut.rst_n_i = 0;
    for (int i = 0; i < 4; ++i) Tick();
    dut.rst_n_i = 1;
    Tick();
  }

  void CfgWrite(uint8_t op, uint16_t idx, uint8_t subw, uint64_t data) {
    dut.cfg_valid_i = 1; dut.cfg_op_i = op; dut.cfg_idx_i = idx;
    dut.cfg_subword_i = subw; dut.cfg_data_i = data;
    Tick();
    dut.cfg_valid_i = 0;
  }

  void Xcmd(uint8_t op, uint64_t arg = 0) {
    dut.xcmd_valid_i = 1; dut.xcmd_op_i = op; dut.xcmd_arg_i = arg;
    Tick();
    dut.xcmd_valid_i = 0;
  }

  void SetLinmem(bool en, uint64_t base, uint64_t limit) {
    dut.linmem_cfg_we_i = 1; dut.linmem_cfg_en_i = en ? 1 : 0;
    dut.linmem_base_i = base; dut.linmem_limit_i = limit;
    Tick();
    dut.linmem_cfg_we_i = 0;
  }

  void FenceI() { dut.fence_i_i = 1; Tick(); dut.fence_i_i = 0; }
  void CohInvPage(uint64_t phys_page) {
    dut.coh_inv_valid_i = 1;
    dut.coh_inv_addr_i  = phys_page << 12;
    Tick();
    dut.coh_inv_valid_i = 0;
    dut.coh_inv_addr_i  = 0;
  }
  void CommitArch() { dut.arch_commit_i = 1; Tick(); dut.arch_commit_i = 0; }

  void ResetStackRatOnly() {
    // Roll back Stack-RAT to arch_sp=0 while leaving C-Stack untouched!
    dut.rollback_valid_i = 1;
    dut.rollback_to_arch_i = 1;
    Tick();
    dut.rollback_valid_i = 0;
    dut.rollback_to_arch_i = 0;
  }

  void FlushAndResetStacks() {
    dut.flush_i = 1; Tick(); dut.flush_i = 0;
    ResetStackRatOnly();
  }

  uint8_t GetHwStackRat(uint32_t slot) const {
    return static_cast<uint8_t>(GetBits64(dut.f_emit_stack_rat_o, slot * 6u, 6u));
  }

  void LoadWasmPackR01() {
    dut.mode_key_i = 1;
    Xcmd(XCMD_STAGE, 0);
    Check(dut.xcmd_ok_o == 1, "STAGE xcmd_ok");
    CfgWrite(CFG_MANIFEST, 0, 0, wasm_std_chimera::kManifestSw0);
    CfgWrite(CFG_MANIFEST, 0, 1, wasm_std_chimera::kManifestSw1);
    CfgWrite(CFG_MANIFEST, 0, 2, wasm_std_chimera::kManifestSw2);
    CfgWrite(CFG_MANIFEST, 0, 3, wasm_std_chimera::kManifestSw3);
    CfgWrite(CFG_LUT_CTRL, 0, 0, wasm_std_chimera::kLutCtrlWord);
    for (const auto& e : wasm_std_chimera::GetLutEntries()) {
      CfgWrite(CFG_LUT_ENTRY, e.idx, 0, e.sw0);
      CfgWrite(CFG_LUT_ENTRY, e.idx, 1, e.sw1);
      CfgWrite(CFG_LUT_ENTRY, e.idx, 2, e.sw2);
    }
    for (const auto& c : wasm_std_chimera::GetCamEntries()) {
      const uint16_t cam_idx = static_cast<uint16_t>(c.idx) << 5;
      CfgWrite(CFG_CAM, cam_idx, 0, c.mask);
      CfgWrite(CFG_CAM, cam_idx, 1, c.pat);
      CfgWrite(CFG_CAM, cam_idx, 2, c.ctrl);
      CfgWrite(CFG_CAM, cam_idx, 3, c.desc);
      CfgWrite(CFG_CAM, cam_idx, 4, c.imm);
    }
    const auto& prog = wasm_std_chimera::GetParseVmProg();
    for (size_t i = 0; i < prog.size(); ++i) {
      CfgWrite(CFG_PARSE_PROG, static_cast<uint16_t>(i), 0, prog[i]);
    }
    for (const auto& t : wasm_std_chimera::GetTplEntries()) {
      CfgWrite(CFG_EMIT_TPL, t.idx, 0, t.word);
    }
    Xcmd(XCMD_VALIDATE, 0);
    Check(dut.xcmd_ok_o == 1, "VALIDATE passed");
    Xcmd(XCMD_ACTIVATE, 0);
    for (int t = 0; t < 8 && dut.pack_state_o != PACK_ACTIVE; ++t) Tick();
    Check(dut.pack_state_o == PACK_ACTIVE, "R01 pack activated cleanly");
    Xcmd(XCMD_ENTER, 0);
    Check(dut.chimera_entered_o == 1, "Chimera v2 active after ENTER");
    SetLinmem(true, kLinmemBase, kLinmemLimit);
  }

  std::vector<EmittedUop> SampleEmitted() const {
    std::vector<EmittedUop> out;
    const uint32_t vmask = dut.emit_valid_o;
    for (uint32_t s = 0; s < EMIT_W; ++s) {
      if (!((vmask >> s) & 1u)) continue;
      EmittedUop u;
      u.cls         = static_cast<uint8_t>(GetField64(dut.emit_class_o,    s * 3u,  3u));
      u.dom         = static_cast<uint8_t>(GetField64(dut.emit_domain_o,   s * 2u,  2u));
      u.rd          = static_cast<uint8_t>(GetField64(dut.emit_rd_o,       s * 6u,  6u));
      u.rs1         = static_cast<uint8_t>(GetField64(dut.emit_rs1_o,      s * 6u,  6u));
      u.rs2         = static_cast<uint8_t>(GetField64(dut.emit_rs2_o,      s * 6u,  6u));
      u.rs3         = static_cast<uint8_t>(GetField64(dut.emit_rs3_o,      s * 6u,  6u));
      u.imm         = GetField64(dut.emit_imm_o,      s * 64u, 64u);
      u.pc          = GetField64(dut.emit_pc_o,       s * 64u, 64u);
      u.op          = static_cast<uint8_t>(GetField64(dut.emit_op_o,       s * 6u,  6u));
      u.mem_size    = static_cast<uint8_t>(GetField64(dut.emit_mem_size_o, s * 3u,  3u));
      u.use_imm     = ((dut.emit_use_imm_o     >> s) & 1u) != 0;
      u.is_linmem   = ((dut.emit_is_linmem_o   >> s) & 1u) != 0;
      u.bounds_ok   = ((dut.emit_bounds_ok_o   >> s) & 1u) != 0;
      u.macro_first = ((dut.emit_macro_first_o >> s) & 1u) != 0;
      u.macro_last  = ((dut.emit_macro_last_o  >> s) & 1u) != 0;
      u.store_auth  = ((dut.emit_store_auth_o  >> s) & 1u) != 0;
      u.op_flag0    = ((dut.emit_op_flag0_o    >> s) & 1u) != 0;
      u.op_flag1    = ((dut.emit_op_flag1_o    >> s) & 1u) != 0;
      u.ztso        = ((dut.emit_ztso_o        >> s) & 1u) != 0;
      out.push_back(u);
    }
    return out;
  }
};

bool IsControlOp(uint8_t op) {
  return (op == 0x02 || op == 0x03 || op == 0x04 || op == 0x05 ||
          op == 0x0B || op == 0x0C || op == 0x0D || op == 0x0E ||
          op == 0x0F || op == 0x10 || op == 0x11);
}

std::vector<uint8_t> EncodeI64Const(int64_t v) {
  std::vector<uint8_t> out;
  out.push_back(0x42u);
  for (;;) {
    uint8_t b = static_cast<uint8_t>(v & 0x7F);
    v >>= 7;
    if ((v == 0 && (b & 0x40) == 0) || (v == -1 && (b & 0x40) != 0)) {
      out.push_back(b);
      break;
    }
    out.push_back(b | 0x80u);
  }
  return out;
}

struct SavedCallFrame {
  uint32_t func_idx = 0;
  uint32_t ret_pc = 0;
  uint32_t block_depth = 0;
  uint8_t  callee_n_results = 0;
  std::array<uint64_t, 24> saved_locals{};
  std::vector<uint64_t> saved_stack;
};

struct RunMetrics {
  uint64_t result_u64    = 0;
  uint64_t fe_cycles     = 0;
  uint64_t total_cycles  = 0;
  uint64_t wasm_ops      = 0;
  uint64_t native_uops   = 0;
  uint64_t duc_hits      = 0;
  uint64_t duc_misses    = 0;
  uint64_t stack_folds   = 0;
  uint64_t tramp_ops     = 0;
  // Marker-window metrics (for Dhrystone Start_Timer..Stop_Timer)
  bool     has_marker    = false;
  uint64_t mk_fe_cycles  = 0;
  uint64_t mk_tot_cycles = 0;
  uint64_t mk_wasm_ops   = 0;
  uint64_t mk_uops       = 0;
  uint64_t mk_duc_hits   = 0;
  uint64_t mk_duc_misses = 0;
  uint64_t mk_folds      = 0;
};

RunMetrics RunWasmExport(FeHarness& h, Backend& bk, const wasm_std_chimera::StdWasmModule& mod,
                         const std::string& export_name, bool reset_mem_and_duc) {
  RunMetrics m;
  if (reset_mem_and_duc) {
    bk.Reset(mod.init_mem, mod.global0_init);
    h.dut.mode_key_i = 1;
    h.FenceI();
  }
  // Reset pipeline & stacks cleanly before invocation
  h.FlushAndResetStacks();
  // Drain C-Stack to 0
  while (h.dut.cstack_sp_o > 0) {
    h.dut.cstack_cmd_valid_i = 1;
    h.dut.cstack_cmd_op_i = CFOP_POP_END;
    h.Tick();
    h.dut.cstack_cmd_valid_i = 0;
  }
  h.CommitArch();

  uint32_t cur_fn_idx = mod.exports.at(export_name);
  const auto* cur_fn = &mod.funcs[cur_fn_idx];
  uint32_t pc = 0;
  uint32_t func_block_depth = 0;
  for (int r = 0; r < 24; ++r) bk.xreg[8 + r] = 0;

  const uint64_t base_fe_cyc    = h.cycles;
  const uint64_t base_ret_cyc   = bk.max_retire_cyc;
  const uint32_t base_duc_hit   = h.dut.o_duc_hit_ctr_o;
  const uint32_t base_duc_miss  = h.dut.o_duc_miss_ctr_o;
  const uint32_t base_guest_ops = h.dut.o_guest_op_ctr_o;
  const uint32_t base_uops      = h.dut.o_emit_uop_ctr_o;
  const uint32_t base_folds     = h.dut.o_fold_ctr_o;

  uint64_t mk_s_fe = 0, mk_s_ret = 0, mk_s_ops = 0, mk_s_uops = 0, mk_s_dh = 0, mk_s_dm = 0, mk_s_fl = 0;
  uint64_t mk_e_fe = 0, mk_e_ret = 0, mk_e_ops = 0, mk_e_uops = 0, mk_e_dh = 0, mk_e_dm = 0, mk_e_fl = 0;
  uint64_t tramp_ops = 0;
  uint64_t mk_s_tramp = 0, mk_e_tramp = 0;

  std::vector<SavedCallFrame> call_stack;
  bool done = false;
  uint64_t guard = 0;

  auto drain_and_exec = [&](EmittedUop* out_br, bool* out_saw_br) {
    auto uops = h.SampleEmitted();
    if (!uops.empty()) {
      const uint64_t disp_c = (h.cycles - base_fe_cyc) + base_ret_cyc;
      for (const auto& u : uops) {
        bool hit_s = false, hit_e = false;
        bk.ExecUop(u, disp_c, hit_s, hit_e);
        if (hit_s) {
          mk_s_fe    = h.cycles;
          mk_s_ret   = bk.max_retire_cyc;
          mk_s_ops   = h.dut.o_guest_op_ctr_o;
          mk_s_uops  = h.dut.o_emit_uop_ctr_o;
          mk_s_dh    = h.dut.o_duc_hit_ctr_o;
          mk_s_dm    = h.dut.o_duc_miss_ctr_o;
          mk_s_fl    = h.dut.o_fold_ctr_o;
          mk_s_tramp = tramp_ops;
        }
        if (hit_e) {
          mk_e_fe    = h.cycles;
          mk_e_ret   = bk.max_retire_cyc;
          mk_e_ops   = h.dut.o_guest_op_ctr_o;
          mk_e_uops  = h.dut.o_emit_uop_ctr_o;
          mk_e_dh    = h.dut.o_duc_hit_ctr_o;
          mk_e_dm    = h.dut.o_duc_miss_ctr_o;
          mk_e_fl    = h.dut.o_fold_ctr_o;
          mk_e_tramp = tramp_ops;
        }
        if (out_br && u.cls == UOP_BRANCH) {
          *out_br = u;
          *out_saw_br = true;
        }
      }
    }
  };

  auto tick_exec = [&]() {
    drain_and_exec(nullptr, nullptr);
    h.Tick();
  };

  auto flush_fe = [&](EmittedUop* out_br = nullptr, bool* out_saw_br = nullptr) {
    h.dut.fetch_valid_i = 0;
    for (int i = 0; i < 8; ++i) {
      drain_and_exec(out_br, out_saw_br);
      if (out_saw_br && *out_saw_br) {
        h.Tick();
        break;
      }
      if (!h.dut.macro_inflight_o && h.dut.emit_valid_o == 0) break;
      h.Tick();
    }
  };

  auto feed_raw_op = [&](uint64_t virt_pc, uint64_t phys_pg, const uint8_t* bytes,
                         size_t avail, bool force_flush, uint8_t& c_bytes, uint8_t& c_ops,
                         uint16_t code_gen = 1u) {
    h.dut.fetch_valid_i        = 1;
    h.dut.fetch_pc_i           = virt_pc;
    h.dut.fetch_phys_page_i    = phys_pg;
    h.dut.fetch_code_gen_i     = code_gen;
    h.dut.fetch_bundle_flush_i = force_flush ? 1 : 0;
    h.dut.fetch_linmem_addr_i  = 0;
    for (size_t w = 0; w < 4; ++w) h.dut.fetch_bytes_i[w] = 0;
    const size_t n = std::min<size_t>(16, avail);
    h.dut.fetch_valid_bytes_i = static_cast<uint8_t>(n);
    for (size_t b = 0; b < n; ++b) {
      SetBits64(h.dut.fetch_bytes_i, static_cast<uint32_t>(b * 8), 8, bytes[b]);
    }
    h.dut.eval();

    bool consumed = false;
    c_bytes = 0;
    c_ops = 0;
    for (int wait = 0; wait < 40 && !consumed; ++wait) {
      drain_and_exec(nullptr, nullptr);
      h.dut.eval();
      if (h.dut.oob_trap_o || h.dut.trap_valid_o) {
        std::fprintf(stderr, "FATAL: trap code=%u oob=%u at fn=%u pc=%u op=0x%02x\n",
                     unsigned(h.dut.trap_code_o), unsigned(h.dut.oob_trap_o), cur_fn_idx, pc,
                     (pc < cur_fn->code.size()) ? cur_fn->code[pc] : 0u);
        std::exit(3);
      }
      if (h.dut.fetch_consumed_valid_o) {
        consumed = true;
        c_bytes  = h.dut.fetch_consumed_bytes_o;
        c_ops    = h.dut.fetch_consumed_ops_o;
      }
      const bool acc = (h.dut.fetch_ready_o != 0);
      h.Tick();
      if (acc) h.dut.fetch_valid_i = 0;
    }
    h.Check(consumed && c_bytes > 0, "frontend consumed bytes");
  };

  auto drain_stack_rat_to_zero = [&]() {
    // Drop remaining Stack-RAT slots cleanly via hardware `drop` (0x1a) WITHOUT
    // rolling back Hardware C-Stack!
    while (h.dut.sp_depth_o > 0) {
      const uint32_t sp_now = h.dut.sp_depth_o;
      const uint32_t batch = std::min<uint32_t>(sp_now, EMIT_W);
      uint8_t drops[4] = {0x1Au, 0x1Au, 0x1Au, 0x1Au};
      uint8_t cb = 0, co = 0;
      feed_raw_op(0xF8000ULL + (static_cast<uint64_t>(batch) << 4), 0x800FEULL,
                  drops, batch, /*force_flush=*/true, cb, co, /*code_gen=*/1u);
      tramp_ops += co;
      flush_fe();
    }
  };

  auto restore_stack_via_trampoline = [&](const std::vector<uint64_t>& vals) {
    drain_stack_rat_to_zero();
    // Invalidate ONLY the dedicated trampoline page (0x8000F) so real Wasm DuC entries stay 100% hot!
    h.CohInvPage(0x8000FULL);
    uint64_t tpc = 0xF0000ULL;
    for (uint64_t v : vals) {
      auto enc = EncodeI64Const(static_cast<int64_t>(v));
      uint8_t cb = 0, co = 0;
      feed_raw_op(tpc, 0x8000FULL, enc.data(), enc.size(),
                  /*force_flush=*/true, cb, co, /*code_gen=*/1u);
      tramp_ops += co;
      tpc += 16;
    }
    flush_fe();
  };

  auto do_return = [&]() {
    const uint8_t nres = cur_fn->n_results;
    uint64_t ret_val = 0;
    uint8_t ret_reg = 0;
    if (nres > 0) {
      const uint32_t sp = h.dut.sp_depth_o;
      h.Check(sp >= 1, "return has value on Stack-RAT");
      ret_reg = h.GetHwStackRat(sp - 1);
      ret_val = bk.xreg[ret_reg];
    }
    if (call_stack.empty()) {
      m.result_u64 = ret_val;
      done = true;
      return;
    }
    // Pop any remaining inner structured blocks of the returning function from C-Stack
    while (func_block_depth > 0) {
      h.dut.cstack_cmd_valid_i = 1;
      h.dut.cstack_cmd_op_i = CFOP_POP_END;
      h.Tick();
      h.dut.cstack_cmd_valid_i = 0;
      --func_block_depth;
    }
    // Pop CF_CALL from Hardware C-Stack!
    h.dut.cstack_cmd_valid_i = 1;
    h.dut.cstack_cmd_op_i    = CFOP_CALL_RET;
    h.dut.cstack_cmd_cond_i  = 1;  // POP_RET
    h.dut.eval();
    h.Check(h.dut.cstack_br_valid_o == 1, "C-Stack POP_RET resolved");
    const uint32_t hw_ret_pc = static_cast<uint32_t>(h.dut.cstack_br_target_o);
    h.Tick();
    h.dut.cstack_cmd_valid_i = 0;
    h.dut.cstack_cmd_cond_i  = 0;

    const SavedCallFrame fr = call_stack.back();
    call_stack.pop_back();
    h.Check(hw_ret_pc == fr.ret_pc, "C-Stack ret_pc matches caller");
    for (int r = 0; r < 24; ++r) bk.xreg[8 + r] = fr.saved_locals[r];

    if (fr.saved_stack.empty() && nres == 0) {
      if (h.dut.sp_depth_o != 0) drain_stack_rat_to_zero();
    } else if (fr.saved_stack.empty() && nres == 1 && h.dut.sp_depth_o == 1 && ret_reg >= 32) {
      // Zero-cost return! TempSSA register >= 32 is untouched by caller local restore!
    } else {
      std::vector<uint64_t> restored = fr.saved_stack;
      if (nres > 0) restored.push_back(ret_val);
      restore_stack_via_trampoline(restored);
    }
    cur_fn_idx       = fr.func_idx;
    cur_fn           = &mod.funcs[cur_fn_idx];
    pc               = hw_ret_pc;
    func_block_depth = fr.block_depth;
  };

  auto do_branch = [&](uint32_t depth, bool is_cond, bool taken, uint32_t fallthrough_pc) {
    if (!taken) {
      pc = fallthrough_pc;
      return;
    }
    if (depth == func_block_depth) {
      do_return();
      return;
    }
    h.Check(depth < func_block_depth, "branch depth within function block depth");
    h.dut.cstack_cmd_valid_i = 1;
    h.dut.cstack_cmd_op_i    = CFOP_BRANCH;
    h.dut.cstack_cmd_depth_i = static_cast<uint8_t>(depth & 0x1Fu);
    h.dut.cstack_cmd_cond_i  = is_cond ? 1 : 0;
    h.dut.cstack_cmd_taken_i = 1;
    h.dut.eval();
    const bool do_br = (h.dut.cstack_br_valid_o != 0);
    const uint32_t tgt = static_cast<uint32_t>(h.dut.cstack_br_target_o);
    const uint32_t cstack_before = h.dut.cstack_sp_o;
    h.Tick();
    const uint32_t cstack_after = h.dut.cstack_sp_o;
    h.dut.cstack_cmd_valid_i = 0;
    h.dut.cstack_cmd_cond_i  = 0;
    h.dut.cstack_cmd_taken_i = 0;
    func_block_depth -= (cstack_before - cstack_after);
    pc = do_br ? tgt : fallthrough_pc;
  };

  while (!done && guard < 5000000ULL) {
    ++guard;
    const auto& code = cur_fn->code;
    if (pc >= code.size()) break;
    const uint8_t op = code[pc];
    const bool is_cf = IsControlOp(op);
    // Pure structural markers (block, loop, else, inner end) emit 0 backend uops and
    // have zero register data dependency; only conditional/call/return CF ops need
    // the emitter drained to observe the resolved branch/call register value.
    const bool cf_needs_reg = (op == 0x04 || op == 0x0C || op == 0x0D || op == 0x0E ||
                               op == 0x0F || op == 0x10 || op == 0x11 ||
                               (op == 0x0B && func_block_depth == 0));

    // R01 pack bit [18] already prevents CF opcodes from merging into prior superblocks;
    // feed back-to-back into the II=1 pipeline without a redundant pre-flush!
    const uint64_t virt_pc = 0x10000ULL + static_cast<uint64_t>(cur_fn->code_base) + pc;
    const uint64_t phys_pg = 0x80000ULL + (virt_pc >> 12);
    uint8_t cb = 0, co = 0;
    feed_raw_op(virt_pc, phys_pg, code.data() + pc, code.size() - pc,
                /*force_flush=*/is_cf, cb, co, /*code_gen=*/1u);

    if (!is_cf) {
      pc += cb;
      continue;
    }

    // Drain emitter only when a branch/call/return uop must be observed
    EmittedUop br_uop{};
    bool saw_br = false;
    if (cf_needs_reg) {
      flush_fe(&br_uop, &saw_br);
    }

    auto cf_it = cur_fn->cf.find(static_cast<uint16_t>(pc));
    const wasm_std_chimera::CfNode* cfn = (cf_it != cur_fn->cf.end()) ? &cf_it->second : nullptr;

    if (op == 0x02 || op == 0x03) {  // block / loop
      h.Check(cfn != nullptr, "block/loop CF node");
      h.dut.cstack_cmd_valid_i   = 1;
      h.dut.cstack_cmd_op_i      = (op == 0x03) ? CFOP_PUSH_LOOP : CFOP_PUSH_BLOCK;
      h.dut.cstack_cmd_cont_pc_i = cfn->cont_pc;
      h.dut.cstack_cmd_end_pc_i  = static_cast<uint64_t>(cfn->end_pc);
      tick_exec();
      h.dut.cstack_cmd_valid_i   = 0;
      ++func_block_depth;
      pc += cb;
    } else if (op == 0x04) {  // if
      h.Check(cfn != nullptr && saw_br, "if CF node and BR uop");
      const uint32_t cond = static_cast<uint32_t>(bk.xreg[br_uop.rs1]);
      if (cond != 0u) {
        h.dut.cstack_cmd_valid_i   = 1;
        h.dut.cstack_cmd_op_i      = CFOP_PUSH_IF;
        h.dut.cstack_cmd_cont_pc_i = cfn->cont_pc;
        h.dut.cstack_cmd_end_pc_i  = static_cast<uint64_t>(cfn->end_pc);
        tick_exec();
        h.dut.cstack_cmd_valid_i   = 0;
        ++func_block_depth;
        pc += cb;
      } else if (cfn->else_pc >= 0) {
        h.dut.cstack_cmd_valid_i   = 1;
        h.dut.cstack_cmd_op_i      = CFOP_PUSH_IF;
        h.dut.cstack_cmd_cont_pc_i = static_cast<uint64_t>(cfn->else_pc);
        h.dut.cstack_cmd_end_pc_i  = static_cast<uint64_t>(cfn->end_pc);
        tick_exec();
        h.dut.cstack_cmd_valid_i   = 0;
        ++func_block_depth;
        pc = static_cast<uint32_t>(cfn->else_pc);
      } else {
        pc = static_cast<uint32_t>(cfn->end_pc);
      }
    } else if (op == 0x05) {  // else
      h.dut.cstack_cmd_valid_i = 1;
      h.dut.cstack_cmd_op_i    = CFOP_ELSE;
      h.dut.eval();
      const uint32_t ep = static_cast<uint32_t>(h.dut.cstack_br_target_o);
      tick_exec();
      h.dut.cstack_cmd_valid_i = 0;
      --func_block_depth;
      pc = ep;
    } else if (op == 0x0B) {  // end
      if (func_block_depth == 0) {
        do_return();
      } else {
        h.dut.cstack_cmd_valid_i = 1;
        h.dut.cstack_cmd_op_i    = CFOP_POP_END;
        tick_exec();
        h.dut.cstack_cmd_valid_i = 0;
        --func_block_depth;
        pc += cb;
      }
    } else if (op == 0x0C || op == 0x0D) {  // br / br_if
      h.Check(saw_br, "br/br_if emitted BR uop");
      const bool is_cond = (op == 0x0D);
      const bool taken = !is_cond || (static_cast<uint32_t>(bk.xreg[br_uop.rs1]) != 0u);
      const uint32_t depth = static_cast<uint32_t>(br_uop.imm & 0x3Fu);
      do_branch(depth, is_cond, taken, pc + cb);
    } else if (op == 0x0E) {  // br_table
      h.Check(saw_br, "br_table emitted BR uop");
      const auto& bt = cur_fn->br_tables.at(static_cast<uint16_t>(pc));
      const uint32_t sel = static_cast<uint32_t>(bk.xreg[br_uop.rs1]);
      const uint32_t depth = (sel + 1u < bt.targets.size()) ? bt.targets[sel] : bt.targets.back();
      do_branch(depth, /*is_cond=*/false, /*taken=*/true, pc + bt.total_bytes);
    } else if (op == 0x0F) {  // return
      do_return();
    } else if (op == 0x10) {  // call
      h.Check(saw_br, "call emitted BR uop");
      const uint32_t callee_idx = static_cast<uint32_t>(br_uop.imm);
      const auto& cf = mod.funcs[callee_idx];
      const uint32_t sp = h.dut.sp_depth_o;
      h.Check(sp >= cf.n_params, "call stack has params");
      const uint32_t keep = sp - cf.n_params;

      std::vector<uint64_t> args(cf.n_params);
      for (uint32_t p = 0; p < cf.n_params; ++p) {
        args[p] = bk.xreg[h.GetHwStackRat(keep + p)];
      }
      SavedCallFrame fr;
      fr.func_idx = cur_fn_idx;
      fr.ret_pc = pc + cb;
      fr.block_depth = func_block_depth;
      fr.callee_n_results = cf.n_results;
      for (int r = 0; r < 24; ++r) fr.saved_locals[r] = bk.xreg[8 + r];
      fr.saved_stack.resize(keep);
      for (uint32_t k = 0; k < keep; ++k) {
        fr.saved_stack[k] = bk.xreg[h.GetHwStackRat(k)];
      }
      call_stack.push_back(std::move(fr));

      drain_stack_rat_to_zero();
      h.dut.cstack_cmd_valid_i   = 1;
      h.dut.cstack_cmd_op_i      = CFOP_CALL_RET;
      h.dut.cstack_cmd_cond_i    = 0;  // PUSH_CALL
      h.dut.cstack_cmd_cont_pc_i = pc + cb;
      h.dut.cstack_cmd_end_pc_i  = 0;
      h.Tick();
      h.dut.cstack_cmd_valid_i   = 0;

      for (int r = 0; r < 24; ++r) bk.xreg[8 + r] = 0;
      for (uint32_t p = 0; p < cf.n_params; ++p) bk.xreg[8 + p] = args[p];
      cur_fn_idx = callee_idx;
      cur_fn = &mod.funcs[cur_fn_idx];
      pc = 0;
      func_block_depth = 0;
    } else {
      std::fprintf(stderr, "FATAL: unhandled control op 0x%02x at fn=%u pc=%u\n", op, cur_fn_idx, pc);
      std::exit(4);
    }
  }

  flush_fe();
  m.fe_cycles    = h.cycles - base_fe_cyc;
  m.total_cycles = std::max(m.fe_cycles, bk.max_retire_cyc - base_ret_cyc);
  m.wasm_ops     = (h.dut.o_guest_op_ctr_o - base_guest_ops) - tramp_ops;
  m.native_uops  = h.dut.o_emit_uop_ctr_o - base_uops;
  m.duc_hits     = h.dut.o_duc_hit_ctr_o  - base_duc_hit;
  m.duc_misses   = h.dut.o_duc_miss_ctr_o - base_duc_miss;
  m.stack_folds  = h.dut.o_fold_ctr_o     - base_folds;
  m.tramp_ops    = tramp_ops;

  if (bk.saw_marker_start && bk.saw_marker_stop) {
    m.has_marker    = true;
    m.mk_fe_cycles  = mk_e_fe - mk_s_fe;
    m.mk_tot_cycles = std::max(m.mk_fe_cycles, mk_e_ret - mk_s_ret);
    m.mk_wasm_ops   = (mk_e_ops - mk_s_ops) - (mk_e_tramp - mk_s_tramp);
    m.mk_uops       = mk_e_uops - mk_s_uops;
    m.mk_duc_hits   = mk_e_dh - mk_s_dh;
    m.mk_duc_misses = mk_e_dm - mk_s_dm;
    m.mk_folds      = mk_e_fl - mk_s_fl;
  }
  return m;
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);

  FeHarness h;
  h.Reset();
  h.LoadWasmPackR01();

  Backend bk;

  // 1) EEMBC CoreMark 1.0 (unmodified vendor C -> coremark_w3c.wasm)
  const auto& cm_mod = wasm_std_chimera::Get_coremark_w3c();
  auto cm_setup = RunWasmExport(h, bk, cm_mod, "coremark_setup", /*reset_mem_and_duc=*/true);
  h.Check(static_cast<uint32_t>(cm_setup.result_u64) == 0xe9f5u, "CoreMark setup seedcrc == 0xe9f5");
  auto cm_timed_cold = RunWasmExport(h, bk, cm_mod, "coremark_timed", /*reset_mem_and_duc=*/false);
  h.Check(cm_timed_cold.result_u64 == kExpectedCmSig, "CoreMark cold sig == 0xe9f5e7141fd78e3a");
  // Warm DuC run: re-initialize CoreMark data structures cleanly WITHOUT invalidating DuC!
  bk.Reset(cm_mod.init_mem, cm_mod.global0_init);
  auto cm_setup2 = RunWasmExport(h, bk, cm_mod, "coremark_setup", /*reset_mem_and_duc=*/false);
  h.Check(static_cast<uint32_t>(cm_setup2.result_u64) == 0xe9f5u, "CoreMark warm setup seedcrc == 0xe9f5");
  auto cm_timed_warm = RunWasmExport(h, bk, cm_mod, "coremark_timed", /*reset_mem_and_duc=*/false);
  h.Check(cm_timed_warm.result_u64 == kExpectedCmSig, "CoreMark warm sig == 0xe9f5e7141fd78e3a");

  // 2) Dhrystone 2.2 (unmodified vendor C -> dhrystone_w3c.wasm, 200 runs)
  const auto& dh_mod = wasm_std_chimera::Get_dhrystone_w3c();
  auto dh_run = RunWasmExport(h, bk, dh_mod, "run_dhrystone", /*reset_mem_and_duc=*/true);
  h.Check(dh_run.result_u64 == kExpectedDhSig, "Dhrystone 200 runs sig == 0x6b705f33111484ff");
  h.Check(dh_run.has_marker, "Dhrystone captured Start_Timer..Stop_Timer marker window");

  const double cm_cold_score = 1e6 / static_cast<double>(cm_timed_cold.total_cycles);
  const double cm_warm_score = 1e6 / static_cast<double>(cm_timed_warm.total_cycles);
  const double dh_score      = (200.0 * 1e6 / 1757.0) / static_cast<double>(dh_run.mk_tot_cycles);
  const double cm_cold_hit   = 100.0 * cm_timed_cold.duc_hits / std::max<uint64_t>(1, cm_timed_cold.duc_hits + cm_timed_cold.duc_misses);
  const double cm_warm_hit   = 100.0 * cm_timed_warm.duc_hits / std::max<uint64_t>(1, cm_timed_warm.duc_hits + cm_timed_warm.duc_misses);
  const double dh_hit        = 100.0 * dh_run.mk_duc_hits / std::max<uint64_t>(1, dh_run.mk_duc_hits + dh_run.mk_duc_misses);

  std::printf("{\n");
  std::printf("  \"tier\": \"%s\",\n", CHIMERA_TIER_NAME);
  std::printf("  \"emit_w\": %u,\n", EMIT_W);
  std::printf("  \"alu_ports\": %u,\n", CHIMERA_ALU_PORTS);
  std::printf("  \"lsu_ports\": %u,\n", CHIMERA_LSU_PORTS);
  std::printf("  \"errors\": %d,\n", h.errors);
  std::printf("  \"coremark_cold\": {\n");
  std::printf("    \"sig\": \"0x%016llx\", \"wasm_ops\": %llu, \"native_uops\": %llu,\n",
              (unsigned long long)cm_timed_cold.result_u64,
              (unsigned long long)cm_timed_cold.wasm_ops,
              (unsigned long long)cm_timed_cold.native_uops);
  std::printf("    \"fe_cycles\": %llu, \"total_cycles\": %llu, \"coremark_per_mhz\": %.4f,\n",
              (unsigned long long)cm_timed_cold.fe_cycles,
              (unsigned long long)cm_timed_cold.total_cycles, cm_cold_score);
  std::printf("    \"duc_hits\": %llu, \"duc_misses\": %llu, \"duc_hit_pct\": %.2f, \"stack_folds\": %llu, \"tramp_ops\": %llu\n",
              (unsigned long long)cm_timed_cold.duc_hits,
              (unsigned long long)cm_timed_cold.duc_misses, cm_cold_hit,
              (unsigned long long)cm_timed_cold.stack_folds,
              (unsigned long long)cm_timed_cold.tramp_ops);
  std::printf("  },\n");
  std::printf("  \"coremark_warm\": {\n");
  std::printf("    \"sig\": \"0x%016llx\", \"wasm_ops\": %llu, \"native_uops\": %llu,\n",
              (unsigned long long)cm_timed_warm.result_u64,
              (unsigned long long)cm_timed_warm.wasm_ops,
              (unsigned long long)cm_timed_warm.native_uops);
  std::printf("    \"fe_cycles\": %llu, \"total_cycles\": %llu, \"coremark_per_mhz\": %.4f,\n",
              (unsigned long long)cm_timed_warm.fe_cycles,
              (unsigned long long)cm_timed_warm.total_cycles, cm_warm_score);
  std::printf("    \"duc_hits\": %llu, \"duc_misses\": %llu, \"duc_hit_pct\": %.2f, \"stack_folds\": %llu, \"tramp_ops\": %llu\n",
              (unsigned long long)cm_timed_warm.duc_hits,
              (unsigned long long)cm_timed_warm.duc_misses, cm_warm_hit,
              (unsigned long long)cm_timed_warm.stack_folds,
              (unsigned long long)cm_timed_warm.tramp_ops);
  std::printf("  },\n");
  std::printf("  \"dhrystone_200\": {\n");
  std::printf("    \"sig\": \"0x%016llx\", \"wasm_ops\": %llu, \"native_uops\": %llu,\n",
              (unsigned long long)dh_run.result_u64,
              (unsigned long long)dh_run.mk_wasm_ops,
              (unsigned long long)dh_run.mk_uops);
  std::printf("    \"fe_cycles\": %llu, \"total_cycles\": %llu, \"dmips_per_mhz\": %.4f,\n",
              (unsigned long long)dh_run.mk_fe_cycles,
              (unsigned long long)dh_run.mk_tot_cycles, dh_score);
  std::printf("    \"duc_hits\": %llu, \"duc_misses\": %llu, \"duc_hit_pct\": %.2f, \"stack_folds\": %llu, \"tramp_ops\": %llu\n",
              (unsigned long long)dh_run.mk_duc_hits,
              (unsigned long long)dh_run.mk_duc_misses, dh_hit,
              (unsigned long long)dh_run.mk_folds,
              (unsigned long long)dh_run.tramp_ops);
  std::printf("  }\n");
  std::printf("}\n");

  return (h.errors == 0) ? 0 : 1;
}
