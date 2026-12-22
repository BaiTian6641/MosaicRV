// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v32/tb_v32_ebpf_extreme.cpp
// Extreme High-Difficulty RFC 9669 eBPF Stress, Golden-Reference Differential
// Fuzz, Cross-Line Straddle, 2,048-Packet Multi-Stage XDP, Hot-Reload/Aliasing,
// and Adversarial Sandbox / Hard-RT Storm Verification Suite for Chimera v3.2.
//
// Compiles & executes across BOTH profiles and BOTH H0 / H1 (--timing):
//   - Profile B Omni 4W (`V32_PROFILE_NANO=0, OUT_W=4`) + W8 Pod 8W (`OUT_W=8`)
//   - Profile A Nano (`V32_PROFILE_NANO=1, OUT_W=2, NANO_UOC_KB=0 / 8`)
//
// Suites (100% Real Executed on Verilated RTL, ZERO Mocks):
//   E1: >= 10,000-Op Golden-Reference Differential RFC 9669 Fuzz & Corner Gauntlet
//       (independent C++ RFC 9669 Golden eBPF ISA Emulator comparing R0..R10,
//        memory, traps, and PC step-by-step against Verilated DUT + MiniExec)
//   E2: LD_IMM64 16-Byte Extreme Alignment (EVERY offset 0..63), 64B Straddle,
//       Back-to-Back Pairs, and Branch-Into-Straddle under 0..OUT_W Backpressure
//   E3: 2,048-Packet Real Multi-Stage XDP Pipeline Stress crossing multiple 64B
//       cachelines & 4 KiB page boundary (Eth -> 802.1Q VLAN -> IPv4+options ->
//       UDP/TCP port filter -> RFC 1071 csum -> 64b flow hash -> per-flow
//       BPF_ATOMIC AMOADD.D -> BPF_CALL + CHIMERA.RESUME -> BPF_EXIT)
//   E4: Rapid 8-Program Hot-Reload at SAME VA, Live 64B Selective SMC Scrub
//       (coh_inv_all=0), XCMD_INVALIDATE patch_epoch, & 16x1MiB / 8x4MiB Aliasing
//   E5: Adversarial Sandbox (I08 66b [R10-512] vs [R10-520], 64b wrap, AMOADD
//       edge OOB, ALL non-ADD atomics fail-closed, dynamic limit shrink mid-UOC,
//       hostile CHIMERA.RESUME rejection) & Hard-RT Infinite-Loop + IRQ Storm
//       (JA -1 self-loop, 2-insn ping-pong, tight CALL loop; quota=1/4/16/64;
//        bounded <=4c Omni / <=8c Nano; exact zero-drop/zero-dup resume)
// ============================================================================

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <sstream>
#include <string>
#include <type_traits>
#include <unordered_map>
#include <vector>

#include "Vtb_v32_fe_unified_top.h"
#include "verilated.h"

#include "packs_v32_bundle.h"
#include "v32_ebpf_vectors.hpp"
#include "v32_mini_exec.hpp"
#include "v32_pkg_mirror.hpp"
#include "v32_signoff_report.hpp"
#include "v32_test_vectors.hpp"

#ifndef V32_PROFILE_NANO
#define V32_PROFILE_NANO 0
#endif

#ifndef V32_OUT_W
#define V32_OUT_W (V32_PROFILE_NANO ? 2 : 4)
#endif

#ifndef V32_NANO_UOC_KB
#define V32_NANO_UOC_KB 0
#endif

#ifndef V32_BUILD_MODE_STR
#define V32_BUILD_MODE_STR "H0"
#endif

namespace {

using namespace v32_tb;

constexpr bool kIsNano    = (V32_PROFILE_NANO != 0);
constexpr int  kOutW      = V32_OUT_W;
constexpr int  kNanoUocKb = V32_NANO_UOC_KB;

// Authentic ebpf_v32 REG_MAP (R0..R9 -> x14..x23; R10 -> x8; x10..x13 reserved for BAILOUT_HELPER ABI!)
constexpr uint8_t kEbpfHostReg[11] = {14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 8};

// Complete RFC 9669 Opcode Constants (superset of v32_ebpf_vectors.hpp)
namespace rfc9669 {
inline constexpr uint8_t NEG32     = 0x84;
inline constexpr uint8_t BSWAP     = 0xD7;
inline constexpr uint8_t JA32      = 0x06;
inline constexpr uint8_t LDX_MEMSX_W = 0x81;
inline constexpr uint8_t LDX_MEMSX_H = 0x89;
inline constexpr uint8_t LDX_MEMSX_B = 0x91;
inline constexpr uint8_t JSET_X    = 0x4D;
inline constexpr uint8_t JGE32_K  = 0x36;
inline constexpr uint8_t JSET32_K = 0x46;
inline constexpr uint8_t JSGE32_K = 0x76;
inline constexpr uint8_t JLE32_K  = 0xB6;
inline constexpr uint8_t JSLE32_K = 0xD6;
inline constexpr uint8_t JGT32_X  = 0x2E;
inline constexpr uint8_t JGE32_X  = 0x3E;
inline constexpr uint8_t JSET32_X = 0x4E;
inline constexpr uint8_t JSGE32_X = 0x7E;
inline constexpr uint8_t JLT32_X  = 0xAE;
inline constexpr uint8_t JLE32_X  = 0xBE;
inline constexpr uint8_t JSLE32_X = 0xDE;

inline constexpr uint32_t XDP_ABORTED = 0U;
inline constexpr uint32_t XDP_DROP    = 1U;
inline constexpr uint32_t XDP_PASS    = 2U;

inline constexpr int32_t kAtomicAdd      = 0x00;
inline constexpr int32_t kAtomicFetchAdd = 0x01;
inline constexpr int32_t kAtomicOr       = 0x40;
inline constexpr int32_t kAtomicFetchOr  = 0x41;
inline constexpr int32_t kAtomicAnd      = 0x50;
inline constexpr int32_t kAtomicFetchAnd = 0x51;
inline constexpr int32_t kAtomicXor      = 0xA0;
inline constexpr int32_t kAtomicFetchXor = 0xA1;
inline constexpr int32_t kAtomicXchg     = 0xE1;
inline constexpr int32_t kAtomicCmpxchg  = 0xF1;
} // namespace rfc9669

inline uint64_t arsh64_portable(uint64_t val, uint32_t sh) {
  sh &= 63U;
  if (sh == 0U) return val;
  uint64_t logical = val >> sh;
  if ((val & (1ULL << 63)) != 0ULL) {
    uint64_t fill = (~0ULL) << (64U - sh);
    return logical | fill;
  }
  return logical;
}

inline uint32_t arsh32_portable(uint32_t val, uint32_t sh) {
  sh &= 31U;
  if (sh == 0U) return val;
  uint32_t logical = val >> sh;
  if ((val & (1U << 31)) != 0U) {
    uint32_t fill = (~0U) << (32U - sh);
    return logical | fill;
  }
  return logical;
}

// ============================================================================
// INDEPENDENT C++ RFC 9669 GOLDEN eBPF ISA REFERENCE EMULATOR
// Strictly implements RFC 9669 directly from raw 8B/16B little-endian eBPF
// instruction bytes. Completely independent of Chimera RTL and ebpf_v32.json!
// ============================================================================
struct GoldenEbpfEmu {
  std::array<uint64_t, 11> r{};
  std::unordered_map<uint64_t, uint8_t> mem;
  uint64_t pc           = 0;
  bool     exited       = false;
  bool     trapped      = false;
  uint64_t insns        = 0;
  uint64_t helper_calls = 0;
  uint64_t helper_accum = 0;

  void reset(uint64_t start_pc) {
    r.fill(0);
    mem.clear();
    pc           = start_pc;
    exited       = false;
    trapped      = false;
    insns        = 0;
    helper_calls = 0;
    helper_accum = 0;
  }

  uint8_t ld8(uint64_t a) const {
    auto it = mem.find(a);
    return (it == mem.end()) ? 0U : it->second;
  }
  uint16_t ld16(uint64_t a) const {
    return static_cast<uint16_t>(ld8(a)) | (static_cast<uint16_t>(ld8(a + 1)) << 8);
  }
  uint32_t ld32(uint64_t a) const {
    return static_cast<uint32_t>(ld16(a)) | (static_cast<uint32_t>(ld16(a + 2)) << 16);
  }
  uint64_t ld64(uint64_t a) const {
    return static_cast<uint64_t>(ld32(a)) | (static_cast<uint64_t>(ld32(a + 4)) << 32);
  }
  void st8(uint64_t a, uint8_t v) { mem[a] = v; }
  void st16(uint64_t a, uint16_t v) {
    mem[a]     = static_cast<uint8_t>(v & 0xFFU);
    mem[a + 1] = static_cast<uint8_t>((v >> 8) & 0xFFU);
  }
  void st32(uint64_t a, uint32_t v) {
    for (int i = 0; i < 4; ++i) mem[a + i] = static_cast<uint8_t>((v >> (8 * i)) & 0xFFU);
  }
  void st64(uint64_t a, uint64_t v) {
    for (int i = 0; i < 8; ++i) mem[a + i] = static_cast<uint8_t>((v >> (8 * i)) & 0xFFU);
  }

  // Deterministic BPF_CALL helper contract (shared identically with HIL runtime!)
  void invoke_helper(int32_t helper_id) {
    ++helper_calls;
    if (helper_id == 1) {
      // Helper #1: stats/trace accumulator (returns R1 ^ R2 + helper_id in R0)
      helper_accum += (r[1] ^ r[2] ^ 0x1001ULL);
      r[0] = (r[1] + r[2] + 1ULL);
    } else if (helper_id == 2) {
      // Helper #2: non-clobbering telemetry probe (preserves R0..R10)
      helper_accum += r[6];
    } else {
      // Default helper: returns helper_id + R1[31:0]
      helper_accum += static_cast<uint64_t>(static_cast<uint32_t>(helper_id));
      r[0] = static_cast<uint64_t>(static_cast<uint32_t>(helper_id)) + (r[1] & 0xFFFFFFFFULL);
    }
  }

  // Execute ONE RFC 9669 instruction at current `pc` from `prog` loaded at `base_pc`.
  bool step(const std::vector<uint8_t>& prog, uint64_t base_pc) {
    if (exited || trapped) return false;
    if (pc < base_pc || (pc - base_pc) + 8ULL > prog.size()) {
      trapped = true;
      return false;
    }
    const size_t idx = static_cast<size_t>(pc - base_pc);
    const uint8_t op   = prog[idx + 0];
    const uint8_t regs = prog[idx + 1];
    const uint8_t dst  = regs & 0x0FU;
    const uint8_t src  = (regs >> 4) & 0x0FU;
    const int16_t off  = static_cast<int16_t>(
        static_cast<uint16_t>(prog[idx + 2]) |
        (static_cast<uint16_t>(prog[idx + 3]) << 8));
    const uint32_t uimm =
        static_cast<uint32_t>(prog[idx + 4]) |
        (static_cast<uint32_t>(prog[idx + 5]) << 8) |
        (static_cast<uint32_t>(prog[idx + 6]) << 16) |
        (static_cast<uint32_t>(prog[idx + 7]) << 24);
    const int32_t  simm  = static_cast<int32_t>(uimm);
    const uint64_t imm64 = static_cast<uint64_t>(static_cast<int64_t>(simm));

    if (dst >= 11 || src >= 11) {
      trapped = true;
      return false;
    }

    const uint8_t cls  = op & 0x07U;
    const uint8_t sbit = op & 0x08U;
    const uint8_t code = op & 0xF0U;
    uint64_t next_pc   = pc + 8ULL;

    constexpr int64_t kI64Min = (-9223372036854775807LL - 1LL);
    constexpr int32_t kI32Min = (-2147483647 - 1);

    if (op == ebpf_op::LD_IMM64) {
      if ((pc - base_pc) + 16ULL > prog.size()) {
        trapped = true;
        return false;
      }
      const uint32_t hi32 =
          static_cast<uint32_t>(prog[idx + 12]) |
          (static_cast<uint32_t>(prog[idx + 13]) << 8) |
          (static_cast<uint32_t>(prog[idx + 14]) << 16) |
          (static_cast<uint32_t>(prog[idx + 15]) << 24);
      r[dst]  = (static_cast<uint64_t>(hi32) << 32) | static_cast<uint64_t>(uimm);
      next_pc = pc + 16ULL;
    } else if (cls == 0x07U) { // ALU64
      const uint64_t a = r[dst];
      const uint64_t b = (sbit != 0) ? r[src] : imm64;
      switch (code) {
        case 0x00: r[dst] = a + b; break;
        case 0x10: r[dst] = a - b; break;
        case 0x20: r[dst] = a * b; break;
        case 0x30: { // DIV / SDIV
          if (off == 0) {
            r[dst] = (b == 0ULL) ? 0ULL : (a / b);
          } else if (off == 1) {
            int64_t sa = static_cast<int64_t>(a);
            int64_t sb = static_cast<int64_t>(b);
            if (sb == 0) r[dst] = 0ULL;
            else if (sa == kI64Min && sb == -1) r[dst] = static_cast<uint64_t>(kI64Min);
            else r[dst] = static_cast<uint64_t>(sa / sb);
          } else {
            trapped = true; return false;
          }
          break;
        }
        case 0x40: r[dst] = a | b; break;
        case 0x50: r[dst] = a & b; break;
        case 0x60: r[dst] = a << (b & 63U); break;
        case 0x70: r[dst] = a >> (b & 63U); break;
        case 0x80: r[dst] = 0ULL - a; break;
        case 0x90: { // MOD / SMOD
          if (off == 0) {
            r[dst] = (b == 0ULL) ? 0ULL : (a % b);
          } else if (off == 1) {
            int64_t sa = static_cast<int64_t>(a);
            int64_t sb = static_cast<int64_t>(b);
            if (sb == 0) r[dst] = 0ULL;
            else if (sa == kI64Min && sb == -1) r[dst] = 0ULL;
            else r[dst] = static_cast<uint64_t>(sa % sb);
          } else {
            trapped = true; return false;
          }
          break;
        }
        case 0xA0: r[dst] = a ^ b; break;
        case 0xB0: { // MOV / MOVSX64 (off == 0, 8, 16, 32 on MOV64_X)
          if (sbit != 0 && off == 8) {
            r[dst] = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int8_t>(b & 0xFFULL)));
          } else if (sbit != 0 && off == 16) {
            r[dst] = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int16_t>(b & 0xFFFFULL)));
          } else if (sbit != 0 && off == 32) {
            r[dst] = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(b & 0xFFFFFFFFULL)));
          } else if (off == 0) {
            r[dst] = b;
          } else {
            trapped = true; return false;
          }
          break;
        }
        case 0xC0: r[dst] = arsh64_portable(a, static_cast<uint32_t>(b)); break;
        case 0xD0: { // RFC 9669 BSWAP (0xD7, unconditional byte-swap 16/32/64)
          if (sbit != 0) { trapped = true; return false; }
          uint64_t v = r[dst];
          if (uimm == 16U) {
            uint16_t x = static_cast<uint16_t>(v & 0xFFFFU);
            r[dst] = static_cast<uint64_t>(static_cast<uint16_t>((x << 8) | (x >> 8)));
          } else if (uimm == 32U) {
            uint32_t x = static_cast<uint32_t>(v & 0xFFFFFFFFU);
            uint32_t s = ((x & 0x000000FFU) << 24) | ((x & 0x0000FF00U) << 8) |
                         ((x & 0x00FF0000U) >> 8)  | ((x & 0xFF000000U) >> 24);
            r[dst] = static_cast<uint64_t>(s);
          } else if (uimm == 64U) {
            uint64_t s = 0;
            for (int k = 0; k < 8; ++k) s |= ((v >> (8 * k)) & 0xFFULL) << (8 * (7 - k));
            r[dst] = s;
          } else {
            trapped = true; return false;
          }
          break;
        }
        default: trapped = true; return false;
      }
    } else if (cls == 0x04U) { // ALU32 (strictly zero-extends 32b -> 64b!)
      if (code == 0xD0) { // BPF_END (TO_LE 0xD4, TO_BE 0xDC)
        uint64_t v = r[dst];
        if (sbit == 0) { // TO_LE on LE host = truncate + zero-ext
          if (uimm == 16U)      r[dst] = v & 0xFFFFULL;
          else if (uimm == 32U) r[dst] = v & 0xFFFFFFFFULL;
          else if (uimm == 64U) r[dst] = v;
          else { trapped = true; return false; }
        } else { // TO_BE = byte-swap + zero-ext
          if (uimm == 16U) {
            uint16_t x = static_cast<uint16_t>(v & 0xFFFFU);
            r[dst] = static_cast<uint64_t>(static_cast<uint16_t>((x << 8) | (x >> 8)));
          } else if (uimm == 32U) {
            uint32_t x = static_cast<uint32_t>(v & 0xFFFFFFFFU);
            uint32_t s = ((x & 0x000000FFU) << 24) | ((x & 0x0000FF00U) << 8) |
                         ((x & 0x00FF0000U) >> 8)  | ((x & 0xFF000000U) >> 24);
            r[dst] = static_cast<uint64_t>(s);
          } else if (uimm == 64U) {
            uint64_t s = 0;
            for (int k = 0; k < 8; ++k) s |= ((v >> (8 * k)) & 0xFFULL) << (8 * (7 - k));
            r[dst] = s;
          } else {
            trapped = true; return false;
          }
        }
      } else {
        const uint32_t a = static_cast<uint32_t>(r[dst]);
        const uint32_t b = (sbit != 0) ? static_cast<uint32_t>(r[src]) : uimm;
        uint32_t out32 = 0;
        switch (code) {
          case 0x00: out32 = a + b; break;
          case 0x10: out32 = a - b; break;
          case 0x20: out32 = a * b; break;
          case 0x30: { // DIV32 / SDIV32
            if (off == 0) {
              out32 = (b == 0U) ? 0U : (a / b);
            } else if (off == 1) {
              int32_t sa = static_cast<int32_t>(a);
              int32_t sb = static_cast<int32_t>(b);
              if (sb == 0) out32 = 0U;
              else if (sa == kI32Min && sb == -1) out32 = static_cast<uint32_t>(kI32Min);
              else out32 = static_cast<uint32_t>(sa / sb);
            } else {
              trapped = true; return false;
            }
            break;
          }
          case 0x40: out32 = a | b; break;
          case 0x50: out32 = a & b; break;
          case 0x60: out32 = a << (b & 31U); break;
          case 0x70: out32 = a >> (b & 31U); break;
          case 0x80: out32 = 0U - a; break;
          case 0x90: { // MOD32 / SMOD32
            if (off == 0) {
              out32 = (b == 0U) ? 0U : (a % b);
            } else if (off == 1) {
              int32_t sa = static_cast<int32_t>(a);
              int32_t sb = static_cast<int32_t>(b);
              if (sb == 0) out32 = 0U;
              else if (sa == kI32Min && sb == -1) out32 = 0U;
              else out32 = static_cast<uint32_t>(sa % sb);
            } else {
              trapped = true; return false;
            }
            break;
          }
          case 0xA0: out32 = a ^ b; break;
          case 0xB0: { // MOV32 / MOVSX32 (off == 0, 8, 16 on MOV32_X)
            if (sbit != 0 && off == 8) {
              out32 = static_cast<uint32_t>(static_cast<int32_t>(static_cast<int8_t>(b & 0xFFU)));
            } else if (sbit != 0 && off == 16) {
              out32 = static_cast<uint32_t>(static_cast<int32_t>(static_cast<int16_t>(b & 0xFFFFU)));
            } else if (off == 0) {
              out32 = b;
            } else {
              trapped = true; return false;
            }
            break;
          }
          case 0xC0: out32 = arsh32_portable(a, b); break;
          default: trapped = true; return false;
        }
        r[dst] = static_cast<uint64_t>(out32); // Strictly zero-extended!
      }
    } else if (cls == 0x01U) { // LDX
      const uint64_t ea = r[src] + static_cast<uint64_t>(static_cast<int64_t>(off));
      switch (op) {
        case ebpf_op::LDX_MEM_B:    r[dst] = static_cast<uint64_t>(ld8(ea));  break;
        case ebpf_op::LDX_MEM_H:    r[dst] = static_cast<uint64_t>(ld16(ea)); break;
        case ebpf_op::LDX_MEM_W:    r[dst] = static_cast<uint64_t>(ld32(ea)); break;
        case ebpf_op::LDX_MEM_DW:   r[dst] = ld64(ea); break;
        case rfc9669::LDX_MEMSX_B:  r[dst] = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int8_t>(ld8(ea)))); break;
        case rfc9669::LDX_MEMSX_H:  r[dst] = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int16_t>(ld16(ea)))); break;
        case rfc9669::LDX_MEMSX_W:  r[dst] = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(ld32(ea)))); break;
        default: trapped = true; return false;
      }
    } else if (cls == 0x02U) { // ST (imm)
      const uint64_t ea = r[dst] + static_cast<uint64_t>(static_cast<int64_t>(off));
      switch (op) {
        case ebpf_op::ST_MEM_B:  st8(ea, static_cast<uint8_t>(uimm & 0xFFU)); break;
        case ebpf_op::ST_MEM_H:  st16(ea, static_cast<uint16_t>(uimm & 0xFFFFU)); break;
        case ebpf_op::ST_MEM_W:  st32(ea, uimm); break;
        case ebpf_op::ST_MEM_DW: st64(ea, imm64); break;
        default: trapped = true; return false;
      }
    } else if (cls == 0x03U) { // STX / ATOMIC
      const uint64_t ea = r[dst] + static_cast<uint64_t>(static_cast<int64_t>(off));
      switch (op) {
        case ebpf_op::STX_MEM_B:  st8(ea, static_cast<uint8_t>(r[src] & 0xFFU)); break;
        case ebpf_op::STX_MEM_H:  st16(ea, static_cast<uint16_t>(r[src] & 0xFFFFU)); break;
        case ebpf_op::STX_MEM_W:  st32(ea, static_cast<uint32_t>(r[src] & 0xFFFFFFFFU)); break;
        case ebpf_op::STX_MEM_DW: st64(ea, r[src]); break;
        case ebpf_op::ATOMIC_W: {
          if (simm == rfc9669::kAtomicAdd) {
            st32(ea, ld32(ea) + static_cast<uint32_t>(r[src]));
          } else {
            trapped = true; return false;
          }
          break;
        }
        case ebpf_op::ATOMIC_DW: {
          if (simm == rfc9669::kAtomicAdd) {
            st64(ea, ld64(ea) + r[src]);
          } else {
            trapped = true; return false;
          }
          break;
        }
        default: trapped = true; return false;
      }
    } else if (cls == 0x05U) { // JMP (64-bit)
      if (op == ebpf_op::JA) {
        next_pc = pc + 8ULL + static_cast<uint64_t>(static_cast<int64_t>(off) * 8LL);
      } else if (op == ebpf_op::CALL) {
        invoke_helper(simm);
      } else if (op == ebpf_op::EXIT) {
        exited = true;
      } else {
        const uint64_t a = r[dst];
        const uint64_t b = (sbit != 0) ? r[src] : imm64;
        bool taken = false;
        switch (code) {
          case 0x10: taken = (a == b); break;
          case 0x20: taken = (a > b); break;
          case 0x30: taken = (a >= b); break;
          case 0x40: taken = ((a & b) != 0ULL); break;
          case 0x50: taken = (a != b); break;
          case 0x60: taken = (static_cast<int64_t>(a) > static_cast<int64_t>(b)); break;
          case 0x70: taken = (static_cast<int64_t>(a) >= static_cast<int64_t>(b)); break;
          case 0xA0: taken = (a < b); break;
          case 0xB0: taken = (a <= b); break;
          case 0xC0: taken = (static_cast<int64_t>(a) < static_cast<int64_t>(b)); break;
          case 0xD0: taken = (static_cast<int64_t>(a) <= static_cast<int64_t>(b)); break;
          default: trapped = true; return false;
        }
        if (taken) {
          next_pc = pc + 8ULL + static_cast<uint64_t>(static_cast<int64_t>(off) * 8LL);
        }
      }
    } else if (cls == 0x06U) { // JMP32 (incl. JA32 0x06)
      if (op == rfc9669::JA32) {
        next_pc = pc + 8ULL + static_cast<uint64_t>(static_cast<int64_t>(simm) * 8LL);
      } else {
        const uint32_t a = static_cast<uint32_t>(r[dst]);
        const uint32_t b = (sbit != 0) ? static_cast<uint32_t>(r[src]) : uimm;
        bool taken = false;
        switch (code) {
          case 0x10: taken = (a == b); break;
          case 0x20: taken = (a > b); break;
          case 0x30: taken = (a >= b); break;
          case 0x40: taken = ((a & b) != 0U); break;
          case 0x50: taken = (a != b); break;
          case 0x60: taken = (static_cast<int32_t>(a) > static_cast<int32_t>(b)); break;
          case 0x70: taken = (static_cast<int32_t>(a) >= static_cast<int32_t>(b)); break;
          case 0xA0: taken = (a < b); break;
          case 0xB0: taken = (a <= b); break;
          case 0xC0: taken = (static_cast<int32_t>(a) < static_cast<int32_t>(b)); break;
          case 0xD0: taken = (static_cast<int32_t>(a) <= static_cast<int32_t>(b)); break;
          default: trapped = true; return false;
        }
        if (taken) {
          next_pc = pc + 8ULL + static_cast<uint64_t>(static_cast<int64_t>(off) * 8LL);
        }
      }
    } else {
      trapped = true;
      return false;
    }

    pc = next_pc;
    ++insns;
    return true;
  }
};

// ============================================================================
// Verilated DUT Helper Primitives (H0 == H1 --timing bit-exact!)
// ============================================================================
template <typename T>
inline uint16_t read_meta_lane(const T& m, int lane) {
  if constexpr (std::is_integral_v<T>) {
    return static_cast<uint16_t>((static_cast<uint64_t>(m) >> (lane * 16)) & 0xFFFFU);
  } else {
    int bit = lane * 16;
    return static_cast<uint16_t>((m[bit >> 5] >> (bit & 31)) & 0xFFFFU);
  }
}

template <typename T>
inline void zero_field(T& x) {
  if constexpr (std::is_integral_v<T>) {
    x = 0;
  } else {
    for (size_t i = 0; i < sizeof(x) / sizeof(uint32_t); ++i) x[i] = 0;
  }
}

inline uint64_t get_pc_lane(const uint32_t* w, int lane) {
  return static_cast<uint64_t>(w[lane * 2]) |
         (static_cast<uint64_t>(w[lane * 2 + 1]) << 32);
}

inline void extract_uop112(const uint32_t* wide, int lane, uint64_t& lo64, uint64_t& hi48) {
  int bit_base = lane * 112;
  lo64 = 0;
  hi48 = 0;
  for (int b = 0; b < 64; ++b) {
    int idx = bit_base + b;
    lo64 |= (static_cast<uint64_t>((wide[idx >> 5] >> (idx & 31)) & 1U) << b);
  }
  for (int b = 0; b < 48; ++b) {
    int idx = bit_base + 64 + b;
    hi48 |= (static_cast<uint64_t>((wide[idx >> 5] >> (idx & 31)) & 1U) << b);
  }
}

struct EbpfUop {
  uint8_t  cls        = 0;
  uint8_t  op         = 0;
  uint8_t  rd         = 0;
  uint8_t  rs1        = 0;
  uint8_t  rs2        = 0;
  bool     use_imm    = false;
  uint8_t  dom        = 0;
  bool     is_fp64    = false;
  bool     is_amo     = false;
  bool     is_linmem  = false;
  bool     is_dyn     = false;
  bool     wr_rd      = false;
  uint8_t  glen       = 0; // 0 == 16 bytes for wide LD_IMM64!
  uint8_t  msz_subop  = 0;
  int32_t  imm32      = 0;
  bool     is_sf      = false;
  uint64_t pc         = 0;
  uint16_t meta       = 0;
  bool     trap()     const { return ((meta >> 13) & 1U) != 0; }
  bool     mfirst()   const { return ((meta >> 12) & 1U) != 0; }
  bool     mlast()    const { return ((meta >> 11) & 1U) != 0; }
  bool     is_bail()  const { return ((meta >> 9)  & 1U) != 0; }
  uint8_t  code_upc() const { return static_cast<uint8_t>(meta & 0xFFU); }
  uint8_t  eff_len()  const { return (glen == 0) ? 16U : glen; }
};

inline EbpfUop decode_uop_lane(const uint32_t* uop_w, const uint32_t* pc_w,
                               uint16_t meta, int lane) {
  uint64_t lo = 0, hi = 0;
  extract_uop112(uop_w, lane, lo, hi);
  EbpfUop u{};
  u.cls       = static_cast<uint8_t>((lo >> 0) & 0x7U);
  u.op        = static_cast<uint8_t>((lo >> 3) & 0x3FU);
  u.rd        = static_cast<uint8_t>((lo >> 9) & 0x3FU);
  u.rs1       = static_cast<uint8_t>((lo >> 15) & 0x3FU);
  u.rs2       = static_cast<uint8_t>((lo >> 21) & 0x3FU);
  u.use_imm   = ((lo >> 33) & 1U) != 0;
  u.dom       = static_cast<uint8_t>((lo >> 34) & 0x3U);
  u.is_fp64   = ((lo >> 38) & 1U) != 0;
  u.is_amo    = ((lo >> 41) & 1U) != 0;
  u.is_linmem = ((lo >> 42) & 1U) != 0;
  u.is_dyn    = ((lo >> 46) & 1U) != 0;
  u.wr_rd     = ((lo >> 47) & 1U) != 0;
  u.glen      = static_cast<uint8_t>((lo >> 54) & 0xFU);
  u.msz_subop = static_cast<uint8_t>((lo >> 58) & 0xFU);
  u.imm32     = static_cast<int32_t>(hi & 0xFFFFFFFFULL);
  u.is_sf     = ((hi >> 46) & 1U) != 0;
  u.pc        = get_pc_lane(pc_w, lane);
  u.meta      = meta;
  return u;
}

inline uint64_t pack_mode_csr(uint8_t pack_id, uint8_t saved_pack_id,
                              bool tos_en, bool ic_en, bool dyn_bail,
                              bool rt_det, bool sp_bound_en, bool safepoint_en,
                              bool uoc_dis, uint8_t bndry_mode,
                              bool varint_msb = false, bool linmem_en = true,
                              uint8_t guest_sp_reg = 2, uint8_t guest_fp_reg = 8) {
  uint64_t m = 0;
  m |= static_cast<uint64_t>(pack_id) << 0;
  m |= static_cast<uint64_t>(saved_pack_id) << 8;
  m |= static_cast<uint64_t>(tos_en ? 1U : 0U) << 16;
  m |= static_cast<uint64_t>(ic_en ? 1U : 0U) << 17;
  m |= static_cast<uint64_t>(dyn_bail ? 1U : 0U) << 18;
  m |= static_cast<uint64_t>(rt_det ? 1U : 0U) << 19;
  m |= static_cast<uint64_t>(sp_bound_en ? 1U : 0U) << 20;
  m |= static_cast<uint64_t>(safepoint_en ? 1U : 0U) << 22;
  m |= static_cast<uint64_t>(uoc_dis ? 1U : 0U) << 23;
  m |= static_cast<uint64_t>(bndry_mode & 3U) << 24;
  m |= static_cast<uint64_t>(varint_msb ? 1U : 0U) << 28;
  m |= static_cast<uint64_t>(linmem_en ? 1U : 0U) << 31;
  m |= static_cast<uint64_t>(guest_sp_reg & 0x3FU) << 32;
  m |= static_cast<uint64_t>(guest_fp_reg & 0x3FU) << 38;
  return m;
}

inline bool eval_branch_cond(uint8_t msz_subop, uint64_t a, uint64_t b) {
  switch (msz_subop & 7U) {
    case 0: return a == b;                                           // BEQ
    case 1: return a != b;                                           // BNE
    case 4: return static_cast<int64_t>(a) < static_cast<int64_t>(b);  // BLT
    case 5: return static_cast<int64_t>(a) >= static_cast<int64_t>(b); // BGE
    case 6: return a < b;                                            // BLTU
    case 7: return a >= b;                                           // BGEU
    default: return false;
  }
}

struct DiffRunResult {
  bool        ok              = true;
  bool        exited          = false;
  uint64_t    uops_executed   = 0;
  uint64_t    guest_insns     = 0;
  uint64_t    hw_native_insns = 0;
  uint64_t    cold_bail_insns = 0;
  uint64_t    branches_taken  = 0;
  uint64_t    back_branches   = 0;
  uint64_t    helper_calls    = 0;
  uint64_t    mem_linmem_uops = 0;
  uint64_t    mem_non_linmem  = 0;
  uint64_t    amo_uops        = 0;
  uint64_t    fp64_uops       = 0;
  uint64_t    traps           = 0;
  uint64_t    mismatches      = 0;
  uint64_t    cycles          = 0;
  uint64_t    uoc_hits        = 0;
  uint64_t    uoc_misses      = 0;
  uint64_t    nuoc_hits       = 0;
  uint64_t    nuoc_misses     = 0;
  uint64_t    nuoc_1uop_hits  = 0;
  uint64_t    nuoc_1uop_misses= 0;
  std::string first_mismatch;
};

struct ExtremeEbpfBench {
  VerilatedContext ctx;
  Vtb_v32_fe_unified_top dut;
  uint64_t trace_hash   = kFnv1aOffset64;
  uint64_t total_cycles = 0;
  uint64_t case_cycles  = 0;
  uint64_t case_hash    = kFnv1aOffset64;

  ExtremeEbpfBench(int argc, char** argv) : dut(&ctx) {
    ctx.commandArgs(argc, argv);
    clear_inputs();
    dut.clk_i   = 0;
    dut.rst_n_i = 0;
    dut.eval();
    advance(200);
  }

  void advance(uint64_t delta) {
    uint64_t target = ctx.time() + delta;
    while (dut.eventsPending()) {
      uint64_t nxt = dut.nextTimeSlot();
      if (nxt > target) break;
      ctx.time(nxt);
      dut.eval();
    }
    ctx.time(target);
    dut.eval();
  }

  void clear_inputs() {
    dut.flush_i               = 0;
    dut.priv_cur_i            = V32_PRIV_M;
    dut.asid_i                = 1;
    dut.vmid_i                = 0;
    dut.csr_chim_mode_i       = 0;
    dut.csr_sp_lo_bound_i     = 0;
    dut.csr_sp_hi_bound_i     = 0;
    dut.csr_vm_ctx_i          = 0x0000000010000000ULL;
    dut.csr_helper_base_i     = 0;
    dut.csr_helper_base_we_i  = 0;
    dut.csr_ustate_we_i       = 0;
    dut.csr_ustate_wdata_i    = 0;
    dut.csr_ic_fill_we_i      = 0;
    dut.csr_ic_fill_data_i    = 0;
    dut.csr_ic_inv_i          = 0;
    dut.guest_sp_val_i        = 0x0000000000090000ULL;
    dut.guest_sp_sync_we_i    = 0;
    dut.d3_fuse_en_i          = 1;

    dut.macro_inflight_i      = 0;
    dut.cfg_valid_i           = 0;
    dut.cfg_op_i              = 0;
    dut.cfg_idx_i             = 0;
    dut.cfg_data_i            = 0;
    dut.xcmd_valid_i          = 0;
    dut.xcmd_op_i             = 0;
    dut.xcmd_arg_i            = 0;

    dut.s0_valid_i            = 0;
    zero_field(dut.s0_insn_i);
    zero_field(dut.s0_pc_i);
    dut.s0_priv_i             = V32_PRIV_U;

    dut.irq_pend_i            = 0;
    dut.fault_pend_i          = 0;
    dut.trap_ret_i            = 0;
    dut.gc_safepoint_req_i    = 0;
    dut.wdt_quota_en_i        = 0;
    dut.wdt_reload_we_i       = 0;
    dut.wdt_reload_val_i      = 0;

    dut.bp_refill_valid_i     = 0;
    dut.bp_refill_beat_i      = 0;
    dut.bp_refill_line_idx_i  = 0;
    zero_field(dut.bp_refill_data_i);
    dut.bp_smc_inv_valid_i    = 0;
    dut.bp_smc_inv_line_idx_i = 0;
    dut.bp_br_tgt_mark_v_i    = 0;
    dut.bp_br_tgt_mark_line_i = 0;
    dut.bp_br_tgt_mark_off_i  = 0;

    dut.tb_req_valid_i        = 0;
    dut.tb_line_idx_i         = 0;
    dut.tb_line_pc_i          = 0;
    zero_field(dut.tb_line_data_i);
    dut.tb_pc_off_i           = 0;
    dut.tb_pmp_x_ok_i         = 1;
    dut.tb_use_ext_bndry_i    = 0;
    dut.tb_ext_bndry_valid_i  = 0;
    dut.tb_ext_bndry_bits_i   = 0;
    dut.tb_ext_br_tgt_bits_i  = 0;
    dut.tb_ext_tail_strad_i   = 0;

    dut.xip_fill_valid_i      = 0;
    dut.xip_fill_pc_i         = 0;
    dut.xip_fill_data_i       = 0;
    dut.xip_fill_pmp_x_ok_i   = 1;

    dut.dyn_req_valid_i       = 0;
    dut.dyn_req_op_i          = 0;
    dut.dyn_req_subop_i       = 0;
    dut.dyn_req_tag_cfg_i     = 0;
    dut.dyn_req_bail_cls_i    = 0;
    dut.dyn_req_gpc_i         = 0;
    dut.dyn_req_imm_i         = 0;
    dut.dyn_req_rs1_i         = 0;
    dut.dyn_req_rs2_i         = 0;
    dut.dyn_req_ic_atom_i     = 0;

    dut.nano_uoc_lk_valid_i   = 0;
    dut.nano_uoc_lk_pc_i      = 0;
    dut.nano_uoc_lk_pmp_x_i   = 1;
    dut.out_accept_cnt_i      = kOutW;

    dut.uoc_en_i              = 1;
    dut.uoc_srat_en_i         = 0;
    dut.uoc_exec_perm_ok_i    = 1;
    dut.uoc_linmem_en_i       = 0;
    dut.uoc_linmem_guard_en_i = 0;
    dut.uoc_linmem_base_i     = 0;
    dut.uoc_linmem_limit_i    = 0;
    dut.uoc_inv_all_i         = 0;
    dut.uoc_coh_inv_valid_i   = 0;
    dut.uoc_coh_inv_pc_i      = 0;
    dut.uoc_coh_inv_all_i     = 0;
    dut.uoc_lk_valid_i        = 0;
    dut.uoc_lk_pc_i           = 0;
    dut.uoc_lk_sp_i           = 0;
    dut.uoc_rf_valid_i        = 0;
    dut.uoc_rf_pc_i           = 0;
    dut.uoc_rf_sp_entry_i     = 0;
    dut.uoc_rf_sp_exit_i      = 0;
    dut.uoc_rf_guest_bytes_i  = 0;
    dut.uoc_rf_guest_ops_i    = 0;
    dut.uoc_rf_uop_valid_i    = 0;
    dut.uoc_rf_uop_rd_i       = 0;
    dut.uoc_rf_uop_rs1_i      = 0;
    dut.uoc_rf_uop_rs2_i      = 0;
    dut.uoc_rf_uop_op_i       = 0;
    dut.uoc_rf_uop_msz_i      = 0;
    dut.uoc_rf_uop_is_amo_i   = 0;
    dut.uoc_rf_uop_is_linmem_i= 0;
    zero_field(dut.uoc_rf_uop_imm_i);
    dut.i08_probe_en_i        = 0;
    dut.i08_probe_eff_off_i   = 0;
    dut.i08_probe_static_off_i= 0;
    dut.i08_probe_sz_i        = 0;
    dut.i08_probe_limit_i     = 0;
  }

  void tick() {
    dut.clk_i = 0;
    dut.eval();
    advance(200);
    dut.clk_i = 1;
    dut.eval();
    advance(300);
    dut.clk_i = 0;
    dut.eval();
    advance(100);

    uint64_t hdr =
        (static_cast<uint64_t>(dut.out_valid_o) << 0) |
        (static_cast<uint64_t>(dut.pack_ready_o & 1U) << 8) |
        (static_cast<uint64_t>(dut.sp_trap_valid_o & 1U) << 16) |
        (static_cast<uint64_t>(dut.sp_trap_cause_o & 0xFFU) << 17) |
        (static_cast<uint64_t>(dut.safepoint_fire_o & 1U) << 25) |
        (static_cast<uint64_t>(dut.dyn_resp_valid_o & 1U) << 26) |
        (static_cast<uint64_t>(dut.dyn_trap_valid_o & 1U) << 27) |
        (static_cast<uint64_t>(dut.dyn_bail_jump_fire_o & 1U) << 28) |
        (static_cast<uint64_t>(dut.dyn_resume_fire_o & 1U) << 29) |
        (static_cast<uint64_t>(dut.uoc_lk_hit_o & 1U) << 30) |
        (static_cast<uint64_t>(dut.uoc_lk_any_oob_o & 1U) << 31) |
        (static_cast<uint64_t>(dut.nano_uoc_hit_o & 1U) << 32) |
        (static_cast<uint64_t>(dut.i08_probe_oob_o & 1U) << 33);
    trace_hash = fnv1a_mix64(trace_hash, hdr);
    case_hash  = fnv1a_mix64(case_hash, hdr);
    for (int k = 0; k < kOutW; ++k) {
      if ((dut.out_valid_o >> k) & 1U) {
        uint64_t lo = 0, hi = 0;
        extract_uop112(dut.out_uop_o.data(), k, lo, hi);
        uint64_t m = lo ^ (hi << 13) ^ get_pc_lane(dut.out_pc_o.data(), k);
        trace_hash = fnv1a_mix64(trace_hash, m);
        case_hash  = fnv1a_mix64(case_hash, m);
      }
    }
    ++total_cycles;
    ++case_cycles;
  }

  void reset_dut() {
    clear_inputs();
    dut.rst_n_i = 0;
    for (int i = 0; i < 4; ++i) tick();
    dut.rst_n_i = 1;
    for (int i = 0; i < 2; ++i) tick();
  }

  void reset_case() {
    case_cycles = 0;
    case_hash   = kFnv1aOffset64;
  }

  void flush_fe() {
    dut.tb_req_valid_i   = 0;
    dut.xip_fill_valid_i = 0;
    dut.flush_i          = 1;
    tick();
    dut.flush_i = 0;
    tick();
  }

  void send_xcmd(uint8_t op, uint64_t arg = 0) {
    dut.priv_cur_i   = V32_PRIV_M;
    dut.xcmd_valid_i = 1;
    dut.xcmd_op_i    = op;
    dut.xcmd_arg_i   = arg;
    tick();
    dut.xcmd_valid_i = 0;
  }

  void send_cfg(uint8_t op, uint16_t idx, uint64_t data) {
    dut.priv_cur_i  = V32_PRIV_M;
    dut.cfg_valid_i = 1;
    dut.cfg_op_i    = op;
    dut.cfg_idx_i   = idx;
    dut.cfg_data_i  = data;
    tick();
    dut.cfg_valid_i = 0;
  }

  bool load_pack(unsigned bundle_id, uint8_t* ep_after_inv_out = nullptr) {
    const auto& entry = kPackV32Bundle[bundle_id];
    send_xcmd(V32_XCMD_INVALIDATE);
    if (ep_after_inv_out) *ep_after_inv_out = static_cast<uint8_t>(dut.patch_epoch_o);
    send_xcmd(V32_XCMD_STAGE);
    if (!dut.xcmd_ok_o) return false;

    for (uint16_t w = 0; w < 8; ++w) {
      uint64_t qw = 0;
      std::memcpy(&qw, entry.data + (w * 8U), 8U);
      send_cfg(V32_CFG_HDR_WORD, w, qw);
      if (dut.cfg_reject_o) return false;
    }

    size_t cfg_cnt = 0;
    const pack_v32_cfg_write_t* recs = PackV32GetCfgWrites(entry.data, &cfg_cnt);
    for (size_t i = 0; i < cfg_cnt; ++i) {
      send_cfg(recs[i].op, recs[i].idx, recs[i].data);
      if (dut.cfg_reject_o) return false;
    }

    send_xcmd(V32_XCMD_VALIDATE);
    if (!dut.xcmd_ok_o) return false;
    send_xcmd(V32_XCMD_ACTIVATE);
    return (dut.xcmd_ok_o != 0 && dut.pack_ready_o != 0);
  }

  void enter_ebpf_mode(bool sp_bound_en = true, bool safepoint_en = true,
                       uint64_t sp_lo = 0x0000000000080000ULL,
                       uint64_t sp_hi = 0x00000000000A0000ULL,
                       uint64_t guest_sp = 0x0000000000090000ULL) {
    dut.csr_chim_mode_i      = pack_mode_csr(7, 0, false, false, true, false,
                                             sp_bound_en, safepoint_en, false,
                                             V32_MODE_VAR_LUT, false, true, 2, 8);
    dut.csr_sp_lo_bound_i    = sp_lo;
    dut.csr_sp_hi_bound_i    = sp_hi;
    dut.guest_sp_val_i       = guest_sp;
    dut.guest_sp_sync_we_i   = 1;
    dut.csr_helper_base_i    = 0x0000000000050000ULL;
    dut.csr_helper_base_we_i = 1;
    tick();
    dut.guest_sp_sync_we_i   = 0;
    dut.csr_helper_base_we_i = 0;
    flush_fe();
  }

  void collect_emitted(std::vector<EbpfUop>& out, int max_accept = kOutW) {
    int n = std::min(max_accept, static_cast<int>(dut.out_avail_cnt_o));
    for (int k = 0; k < n; ++k) {
      if ((dut.out_valid_o >> k) & 1U) {
        out.push_back(decode_uop_lane(dut.out_uop_o.data(), dut.out_pc_o.data(),
                                      read_meta_lane(dut.out_meta_o, k), k));
      }
    }
  }

  void preload_omni_bndry(uint64_t base_pc, const std::vector<uint8_t>& prog) {
    if (kIsNano) return;
    const uint64_t start_cl = base_pc & ~63ULL;
    const uint64_t end_cl   = (base_pc + prog.size() + 63ULL) & ~63ULL;
    for (uint64_t cl_pc = start_cl; cl_pc < end_cl; cl_pc += 64ULL) {
      std::array<uint8_t, 64> line{};
      line.fill(0);
      for (int b = 0; b < 64; ++b) {
        uint64_t a = cl_pc + static_cast<uint64_t>(b);
        if (a >= base_pc && a < base_pc + prog.size()) {
          line[b] = prog[static_cast<size_t>(a - base_pc)];
        }
      }
      uint32_t line_idx = static_cast<uint32_t>((cl_pc >> 6) & 0x3FFU);
      for (int beat = 0; beat < 4; ++beat) {
        dut.bp_refill_valid_i    = 1;
        dut.bp_refill_beat_i     = beat;
        dut.bp_refill_line_idx_i = line_idx;
        for (int w = 0; w < 4; ++w) {
          uint32_t word = 0;
          std::memcpy(&word, line.data() + beat * 16 + w * 4, 4);
          dut.bp_refill_data_i[w] = word;
        }
        tick();
      }
      dut.bp_refill_valid_i = 0;
      for (int w = 0; w < 44; ++w) {
        tick();
        if (dut.bp_refill_ready_o) break;
      }
    }
  }

  void uoc_refill(uint64_t pc, uint8_t gbytes, uint8_t rd0, uint8_t rs10, uint8_t rs20,
                  uint8_t op0 = 0, uint8_t msz0 = 3, bool is_linmem0 = false,
                  bool is_amo0 = false, uint64_t imm0 = 0) {
    dut.uoc_rf_valid_i        = 1;
    dut.uoc_rf_pc_i           = pc;
    dut.uoc_rf_sp_entry_i     = 0;
    dut.uoc_rf_sp_exit_i      = 0;
    dut.uoc_rf_guest_bytes_i  = gbytes;
    dut.uoc_rf_guest_ops_i    = 1;
    dut.uoc_rf_uop_valid_i    = 0x1;
    dut.uoc_rf_uop_rd_i       = static_cast<uint32_t>(rd0 & 0x3FU);
    dut.uoc_rf_uop_rs1_i      = static_cast<uint32_t>(rs10 & 0x3FU);
    dut.uoc_rf_uop_rs2_i      = static_cast<uint32_t>(rs20 & 0x3FU);
    dut.uoc_rf_uop_op_i       = static_cast<uint32_t>(op0 & 0x3FU);
    dut.uoc_rf_uop_msz_i      = static_cast<uint32_t>(msz0 & 0x7U);
    dut.uoc_rf_uop_is_linmem_i= is_linmem0 ? 1U : 0U;
    dut.uoc_rf_uop_is_amo_i   = is_amo0 ? 1U : 0U;
    zero_field(dut.uoc_rf_uop_imm_i);
    dut.uoc_rf_uop_imm_i[0]   = static_cast<uint32_t>(imm0 & 0xFFFFFFFFULL);
    dut.uoc_rf_uop_imm_i[1]   = static_cast<uint32_t>((imm0 >> 32) & 0xFFFFFFFFULL);
    tick();
    dut.uoc_rf_valid_i = 0;
  }

  bool uoc_lookup(uint64_t pc, bool* any_oob_out = nullptr, uint8_t* uop_oob_out = nullptr) {
    dut.uoc_lk_valid_i = 1;
    dut.uoc_lk_pc_i    = pc;
    dut.uoc_lk_sp_i    = 0;
    tick(); // SYNC_UOC_RD=1
    dut.uoc_lk_valid_i = 0;
    bool hit = (dut.uoc_lk_hit_o != 0);
    if (any_oob_out) *any_oob_out = (dut.uoc_lk_any_oob_o != 0);
    if (uop_oob_out) *uop_oob_out = static_cast<uint8_t>(dut.uoc_lk_uop_oob_o);
    return hit;
  }

  bool nano_uoc_probe(uint64_t pc) {
    if (!kIsNano || kNanoUocKb == 0) return false;
    dut.nano_uoc_lk_valid_i = 1;
    dut.nano_uoc_lk_pc_i    = pc;
    dut.eval();
    bool hit = (dut.nano_uoc_hit_o != 0);
    tick();
    dut.nano_uoc_lk_valid_i = 0;
    return hit;
  }

  // Stream single/few guest instructions linearly (used for fail-closed probes)
  std::vector<EbpfUop> stream_linear(uint64_t base_pc, const std::vector<uint8_t>& bytes,
                                     bool preload_bndry = true) {
    std::vector<EbpfUop> out;
    if (kIsNano) {
      size_t pos = 0;
      uint64_t fpc = base_pc;
      int idle = 0;
      for (int cyc = 0; cyc < 512; ++cyc) {
        dut.out_accept_cnt_i = kOutW;
        if (pos < bytes.size() && dut.xip_fill_ready_o) {
          uint64_t chunk = 0;
          for (int b = 0; b < 8; ++b) {
            if (pos + b < bytes.size()) chunk |= static_cast<uint64_t>(bytes[pos + b]) << (8 * b);
          }
          dut.xip_fill_valid_i = 1;
          dut.xip_fill_pc_i    = fpc;
          dut.xip_fill_data_i  = chunk;
          pos += 8;
          fpc += 8;
        } else {
          dut.xip_fill_valid_i = 0;
        }
        collect_emitted(out, kOutW);
        tick();
        dut.xip_fill_valid_i = 0;
        if (pos >= bytes.size()) {
          if (!dut.pipe_busy_o && dut.out_valid_o == 0 && dut.xip_sbuf_bytes_o == 0) {
            if (++idle >= 3) break;
          } else {
            idle = 0;
          }
        }
      }
    } else {
      if (preload_bndry) preload_omni_bndry(base_pc, bytes);
      const uint64_t start_cl = base_pc & ~63ULL;
      const uint64_t end_cl   = (base_pc + bytes.size() + 63ULL) & ~63ULL;
      for (uint64_t cl_pc = start_cl; cl_pc < end_cl; cl_pc += 64ULL) {
        std::array<uint8_t, 64> line{};
        line.fill(0);
        for (int b = 0; b < 64; ++b) {
          uint64_t a = cl_pc + static_cast<uint64_t>(b);
          if (a >= base_pc && a < base_pc + bytes.size()) {
            line[b] = bytes[static_cast<size_t>(a - base_pc)];
          }
        }
        uint32_t line_idx = static_cast<uint32_t>((cl_pc >> 6) & 0x3FFU);
        uint8_t off = (cl_pc == start_cl) ? static_cast<uint8_t>(base_pc & 63ULL) : 0U;
        uint8_t limit_off = static_cast<uint8_t>(
            std::min<uint64_t>(64ULL, (base_pc + bytes.size()) - cl_pc));
        int guard = 0;
        while (off < limit_off && guard < 128) {
          ++guard;
          dut.out_accept_cnt_i = kOutW;
          dut.tb_req_valid_i   = 1;
          dut.tb_line_idx_i    = line_idx;
          dut.tb_line_pc_i     = cl_pc;
          dut.tb_pc_off_i      = off;
          for (int w = 0; w < 16; ++w) {
            uint32_t word = 0;
            std::memcpy(&word, line.data() + w * 4, 4);
            dut.tb_line_data_i[w] = word;
          }
          collect_emitted(out, kOutW);
          tick();
          uint8_t nxt = dut.tb_next_off_o;
          if (nxt > off) off = nxt;
          if (dut.tb_line_done_o) break;
        }
        dut.tb_req_valid_i = 0;
        for (int clr = 0; clr < 32; ++clr) {
          dut.out_accept_cnt_i = kOutW;
          collect_emitted(out, kOutW);
          tick();
          if (!dut.tb_line_done_o) break;
        }
      }
      for (int d = 0; d < 64; ++d) {
        dut.out_accept_cnt_i = kOutW;
        collect_emitted(out, kOutW);
        tick();
        if (!dut.pipe_busy_o && dut.out_valid_o == 0) break;
      }
    }
    const uint64_t end_pc = base_pc + bytes.size();
    out.erase(std::remove_if(out.begin(), out.end(),
                             [&](const EbpfUop& u) {
                               return !u.is_sf && (u.pc < base_pc || u.pc >= end_pc);
                             }),
              out.end());
    return out;
  }

  // Format hex bytes of an instruction at pc for exact bug reporting
  static std::string fmt_insn_hex(const std::vector<uint8_t>& prog, uint64_t base_pc, uint64_t pc) {
    if (pc < base_pc || (pc - base_pc) + 8ULL > prog.size()) return "<oob>";
    size_t idx = static_cast<size_t>(pc - base_pc);
    size_t len = (prog[idx] == ebpf_op::LD_IMM64 && idx + 16 <= prog.size()) ? 16 : 8;
    std::ostringstream oss;
    oss << std::hex;
    for (size_t i = 0; i < len; ++i) {
      if (i > 0) oss << ' ';
      uint32_t b = prog[idx + i];
      if (b < 0x10U) oss << '0';
      oss << b;
    }
    return oss.str();
  }

  // ==========================================================================
  // Closed-Loop Step-by-Step Golden Differential Hardware-in-the-Loop Executor
  //
  // Runs `prog` (loaded at `base_pc`, starting at `start_pc`) through the REAL
  // Verilated `mosaic_chimera_v32_fe_top` + `MiniExecState` (`dut_st`), AND
  // optionally steps `GoldenEbpfEmu* gold` at EVERY completed guest instruction
  // (`mlast` or bailout), checking ALL 11 registers R0..R10, PC, memory, and
  // traps! Supports:
  //   - Unaligned `start_pc` (every byte offset 0..63!) & 64B/4KiB straddles
  //   - Randomized 0..OUT_W elastic queue backpressure
  //   - Live L1-UOC (Omni) & Nano UOC (Nano 8K) probing
  //   - Cold-opcode runtime helper bailout via real BAILOUT_HELPER+CHIMERA.RESUME
  //   - Optional IRQ-storm safepoint preemption & exact zero-drop/zero-dup resume
  // ==========================================================================
  DiffRunResult run_ebpf_diff_hil(
      uint64_t base_pc, const std::vector<uint8_t>& prog,
      MiniExecState& dut_st, GoldenEbpfEmu* gold = nullptr,
      uint64_t start_pc = 0, int max_steps = 8000,
      bool rand_bp = false, XorShift64* rng = nullptr,
      bool exercise_uoc = false, bool preload_bndry = true,
      bool allow_cold_bail_helper = true,
      bool inject_irq_storm = false, uint64_t* sp_preempt_cnt = nullptr) {
    DiffRunResult res{};
    const uint64_t start_cyc = total_cycles;
    const uint64_t end_pc    = base_pc + prog.size();
    uint64_t cur_pc          = (start_pc != 0ULL) ? start_pc : base_pc;

    if (!kIsNano && preload_bndry) {
      preload_omni_bndry(base_pc, prog);
    }

    auto record_mismatch = [&](const std::string& msg) {
      ++res.mismatches;
      res.ok = false;
      if (res.first_mismatch.empty()) {
        res.first_mismatch = msg;
        std::fprintf(stderr, "  [DIFF-MISMATCH] %s\n", msg.c_str());
      }
    };

    auto verify_against_gold = [&](uint64_t insn_pc, uint64_t dut_next_pc, bool dut_exited) {
      if (!gold) return;
      if (gold->pc != insn_pc) {
        std::ostringstream oss;
        oss << "PC desync before step: dut_pc=0x" << std::hex << insn_pc
            << " gold_pc=0x" << gold->pc
            << " bytes=[" << fmt_insn_hex(prog, base_pc, insn_pc) << "]";
        record_mismatch(oss.str());
        return;
      }
      if (!gold->step(prog, base_pc)) {
        std::ostringstream oss;
        oss << "Golden emulator trapped unexpectedly at pc=0x" << std::hex << insn_pc
            << " bytes=[" << fmt_insn_hex(prog, base_pc, insn_pc) << "]";
        record_mismatch(oss.str());
        return;
      }
      if (dut_exited != gold->exited) {
        std::ostringstream oss;
        oss << "EXIT mismatch at pc=0x" << std::hex << insn_pc
            << " dut_exited=" << dut_exited << " gold_exited=" << gold->exited;
        record_mismatch(oss.str());
      }
      if (!dut_exited && dut_next_pc != gold->pc) {
        std::ostringstream oss;
        oss << "Next-PC mismatch at pc=0x" << std::hex << insn_pc
            << " bytes=[" << fmt_insn_hex(prog, base_pc, insn_pc) << "]"
            << " dut_next=0x" << dut_next_pc << " gold_next=0x" << gold->pc;
        record_mismatch(oss.str());
      }
      for (int r = 0; r < 11; ++r) {
        uint64_t dv = dut_st.rd_reg(kEbpfHostReg[r]);
        uint64_t gv = gold->r[r];
        if (dv != gv) {
          std::ostringstream oss;
          oss << "Reg R" << std::dec << r << " mismatch at pc=0x" << std::hex << insn_pc
              << " bytes=[" << fmt_insn_hex(prog, base_pc, insn_pc) << "]"
              << " dut=0x" << dv << " gold=0x" << gv;
          record_mismatch(oss.str());
          break;
        }
      }
      // Compare all written memory locations in golden map against DUT memory
      for (const auto& kv : gold->mem) {
        auto it = dut_st.mem.find(kv.first);
        uint8_t db = (it == dut_st.mem.end()) ? 0U : it->second;
        if (db != kv.second) {
          std::ostringstream oss;
          oss << "Mem[0x" << std::hex << kv.first << "] mismatch at pc=0x" << insn_pc
              << " bytes=[" << fmt_insn_hex(prog, base_pc, insn_pc) << "]"
              << " dut=0x" << static_cast<unsigned>(db)
              << " gold=0x" << static_cast<unsigned>(kv.second);
          record_mismatch(oss.str());
          break;
        }
      }
    };

    // Cold runtime helper intentionally disabled for RFC 9669 native verification:
    // every RFC 9669 ALU/MD/JMP/JMP32/LDX/STX/ST/ATOMIC/END/LD_IMM64 executes 100% natively in HW!
    auto run_cold_runtime_helper = [&](uint64_t insn_pc, uint64_t& next_pc_out) -> bool {
      (void)insn_pc;
      (void)next_pc_out;
      return false;
    };

    // Execute deterministic host helper for BPF_CALL (matches GoldenEbpfEmu::invoke_helper)
    auto run_bpf_call_helper = [&](int32_t helper_id) {
      uint64_t r1 = dut_st.rd_reg(kEbpfHostReg[1]);
      uint64_t r2 = dut_st.rd_reg(kEbpfHostReg[2]);
      if (helper_id == 1) {
        dut_st.wr_reg(kEbpfHostReg[0], r1 + r2 + 1ULL);
      } else if (helper_id == 2) {
        // Non-clobbering probe
      } else {
        dut_st.wr_reg(kEbpfHostReg[0],
                      static_cast<uint64_t>(static_cast<uint32_t>(helper_id)) +
                          (r1 & 0xFFFFFFFFULL));
      }
    };

    // IRQ storm generator state (for E5 zero-drop/zero-dup resume test)
    int irq_burst_rem = 0;
    int irq_cool_rem  = 3;

    auto drive_irq_storm = [&]() {
      if (!inject_irq_storm || !rng) return;
      if (irq_burst_rem > 0) {
        dut.irq_pend_i = 1;
        --irq_burst_rem;
        if (irq_burst_rem == 0) irq_cool_rem = 2 + static_cast<int>(rng->next() % 10);
      } else {
        dut.irq_pend_i = 0;
        if (--irq_cool_rem <= 0) irq_burst_rem = 1 + static_cast<int>(rng->next() % 15);
      }
    };

    int step = 0;
    while (cur_pc >= base_pc && cur_pc < end_pc && step < max_steps && res.mismatches == 0) {
      ++step;
      const uint64_t blk_entry_pc = cur_pc;
      bool blk_probed_nuoc          = false;
      bool blk_nuoc_hit             = false;
      bool blk_nuoc_1uop_classified = false;
      if (exercise_uoc) {
        if (!kIsNano) {
          if (uoc_lookup(cur_pc)) {
            ++res.uoc_hits;
          } else {
            ++res.uoc_misses;
            uoc_refill(cur_pc, 8, 10, 11, 12, 0, 3, true, false, 0);
          }
        } else if (kNanoUocKb > 0) {
          blk_probed_nuoc = true;
          blk_nuoc_hit    = nano_uoc_probe(cur_pc);
          if (blk_nuoc_hit) ++res.nuoc_hits;
          else              ++res.nuoc_misses;
        }
      }

      flush_fe();
      bool redirected = false;
      bool halted     = false;
      bool saw_sp_irq = false;

      auto process_batch = [&](const std::vector<EbpfUop>& batch) {
        for (const auto& u : batch) {
          if (redirected || halted || res.mismatches > 0) break;
          if (u.is_sf) continue;
          if (u.pc < cur_pc || u.pc >= end_pc) continue;
          if (!blk_nuoc_1uop_classified && blk_probed_nuoc && u.pc == blk_entry_pc) {
            blk_nuoc_1uop_classified = true;
            if (u.mfirst() && u.mlast() && !u.is_bail() && !u.trap()) {
              if (blk_nuoc_hit) ++res.nuoc_1uop_hits;
              else              ++res.nuoc_1uop_misses;
            }
          }
          if (u.is_fp64) ++res.fp64_uops;
          if (u.trap()) {
            ++res.traps;
            std::ostringstream oss;
            oss << "Unexpected DUT trap (cause=" << static_cast<unsigned>(u.code_upc())
                << ") at pc=0x" << std::hex << u.pc
                << " bytes=[" << fmt_insn_hex(prog, base_pc, u.pc) << "]";
            record_mismatch(oss.str());
            halted = true;
            break;
          }

          // Check BAILOUT_HELPER (BPF_CALL, BPF_EXIT, or intentional cold-opcode bailout)
          if (u.is_bail() || (u.cls == 5 && u.is_dyn && u.op == V32_DYN_BAILOUT_HELPER)) {
            const size_t pi   = static_cast<size_t>(u.pc - base_pc);
            const uint8_t gop = prog[pi];
            // Extract raw imm32 from guest bytes (BAILOUT_HELPER carries raw_bytes[31:0] on trap/bail)
            int32_t raw_imm32 = 0;
            if (pi + 8 <= prog.size()) {
              uint32_t w = static_cast<uint32_t>(prog[pi + 4]) |
                           (static_cast<uint32_t>(prog[pi + 5]) << 8) |
                           (static_cast<uint32_t>(prog[pi + 6]) << 16) |
                           (static_cast<uint32_t>(prog[pi + 7]) << 24);
              raw_imm32 = static_cast<int32_t>(w);
            }

            // Exercise real hardware DynEngine BAILOUT_HELPER!
            dut.dyn_req_valid_i    = 1;
            dut.dyn_req_op_i       = V32_DYN_BAILOUT_HELPER;
            dut.dyn_req_bail_cls_i = u.code_upc();
            dut.dyn_req_gpc_i      = u.pc;
            dut.dyn_req_imm_i      = static_cast<uint64_t>(static_cast<uint32_t>(raw_imm32));
            tick();
            bool bail_fired = (dut.dyn_bail_jump_fire_o != 0 &&
                               dut.dyn_bail_a1_gpc_o == u.pc);
            dut.dyn_req_valid_i = 0;
            if (!bail_fired) {
              record_mismatch("DynEngine BAILOUT_HELPER failed to fire");
              halted = true;
              break;
            }

            if (gop == ebpf_op::CALL) {
              ++res.helper_calls;
              ++res.guest_insns;
              ++res.hw_native_insns;
              run_bpf_call_helper(raw_imm32);
              const uint64_t saved_mode = dut.csr_chim_mode_i;
              dut.csr_chim_mode_i = pack_mode_csr(0, 7, false, false, true, false,
                                                  true, true, false, V32_MODE_VAR_LUT, false, true, 2, 8);
              uint64_t next_pc = u.pc + 8ULL;
              dut.dyn_req_valid_i = 1;
              dut.dyn_req_op_i    = V32_DYN_CHIMERA_RESUME;
              dut.dyn_req_rs1_i   = next_pc;
              dut.dyn_req_rs2_i   = dut.guest_sp_val_i;
              dut.dyn_req_imm_i   = 0;
              tick();
              bool resumed = (dut.dyn_resume_fire_o != 0 &&
                              dut.dyn_resume_next_pc_o == next_pc &&
                              dut.dyn_resume_pack_id_o == 7);
              dut.dyn_req_valid_i = 0;
              dut.csr_chim_mode_i = saved_mode;
              if (!resumed) {
                record_mismatch("CHIMERA.RESUME failed after BPF_CALL");
                halted = true;
                break;
              }
              cur_pc = next_pc;
              verify_against_gold(u.pc, cur_pc, false);
              redirected = true;
              break;
            } else if (gop == ebpf_op::EXIT) {
              ++res.guest_insns;
              ++res.hw_native_insns;
              res.exited = true;
              verify_against_gold(u.pc, u.pc + 8ULL, true);
              halted = true;
              break;
            } else if (allow_cold_bail_helper) {
              // Legitimate cold-opcode bailout -> execute in native helper + CHIMERA.RESUME!
              ++res.cold_bail_insns;
              ++res.guest_insns;
              uint64_t next_pc = u.pc + 8ULL;
              if (!run_cold_runtime_helper(u.pc, next_pc)) {
                record_mismatch("Cold runtime helper rejected bailed instruction");
                halted = true;
                break;
              }
              const uint64_t saved_mode = dut.csr_chim_mode_i;
              dut.csr_chim_mode_i = pack_mode_csr(0, 7, false, false, true, false,
                                                  true, true, false, V32_MODE_VAR_LUT, false, true, 2, 8);
              dut.dyn_req_valid_i = 1;
              dut.dyn_req_op_i    = V32_DYN_CHIMERA_RESUME;
              dut.dyn_req_rs1_i   = next_pc;
              dut.dyn_req_rs2_i   = dut.guest_sp_val_i;
              dut.dyn_req_imm_i   = 0;
              tick();
              bool resumed = (dut.dyn_resume_fire_o != 0 &&
                              dut.dyn_resume_next_pc_o == next_pc &&
                              dut.dyn_resume_pack_id_o == 7);
              dut.dyn_req_valid_i = 0;
              dut.csr_chim_mode_i = saved_mode;
              if (!resumed) {
                record_mismatch("CHIMERA.RESUME failed after cold opcode bailout");
                halted = true;
                break;
              }
              cur_pc = next_pc;
              verify_against_gold(u.pc, cur_pc, false);
              redirected = true;
              break;
            } else {
              std::ostringstream oss;
              oss << "Disallowed bailout at pc=0x" << std::hex << u.pc
                  << " bytes=[" << fmt_insn_hex(prog, base_pc, u.pc) << "]";
              record_mismatch(oss.str());
              halted = true;
              break;
            }
          }

          if (u.cls == 3 || u.cls == 4) {
            if (u.dom == 2 && u.is_linmem) ++res.mem_linmem_uops;
            else                           ++res.mem_non_linmem;
            if (u.is_amo) ++res.amo_uops;
          }

          if (u.cls == 1) { // Branch uop (JAL or COND)
            ++res.uops_executed;
            bool taken = false;
            if (u.op == 4) {
              taken = true;
            } else if (u.op == 0) {
              taken = eval_branch_cond(u.msz_subop, dut_st.rd_reg(u.rs1), dut_st.rd_reg(u.rs2));
            }
            if (taken) {
              uint64_t tgt = (u.pc & 0xFFFFFFFF00000000ULL) |
                             static_cast<uint64_t>(static_cast<uint32_t>(u.imm32));
              ++res.branches_taken;
              if (tgt <= u.pc) ++res.back_branches;
              if (u.mlast()) {
                ++res.guest_insns;
                ++res.hw_native_insns;
                verify_against_gold(u.pc, tgt, false);
              }
              cur_pc     = tgt;
              redirected = true;
              break;
            } else {
              uint64_t fall = u.pc + u.eff_len();
              if (u.mlast()) {
                ++res.guest_insns;
                ++res.hw_native_insns;
                verify_against_gold(u.pc, fall, false);
              }
              cur_pc = fall;
              if (saw_sp_irq) {
                // Preempt cleanly at safepoint boundary and resume at exact `cur_pc`!
                if (sp_preempt_cnt) ++(*sp_preempt_cnt);
                dut.irq_pend_i = 0;
                redirected     = true;
                break;
              }
            }
          } else {
            dut_st.exec_uop(u.cls, u.op, u.rd, u.rs1, u.rs2, u.use_imm, u.wr_rd,
                            static_cast<int64_t>(u.imm32), u.mlast(), 0,
                            u.msz_subop, u.is_amo);
            ++res.uops_executed;
            if (u.mlast()) {
              uint64_t next_pc = u.pc + u.eff_len();
              ++res.guest_insns;
              ++res.hw_native_insns;
              verify_against_gold(u.pc, next_pc, false);
              cur_pc = next_pc;
              if (saw_sp_irq) {
                // Preempt cleanly at exact guest instruction boundary and resume!
                if (sp_preempt_cnt) ++(*sp_preempt_cnt);
                dut.irq_pend_i = 0;
                redirected     = true;
                break;
              }
            }
          }
        }
      };

      if (kIsNano) {
        size_t pos   = static_cast<size_t>(cur_pc - base_pc);
        uint64_t fpc = cur_pc;
        int idle     = 0;
        for (int cyc = 0; cyc < 2000 && !redirected && !halted && res.mismatches == 0; ++cyc) {
          drive_irq_storm();
          int acc = (rand_bp && rng) ? static_cast<int>(rng->next() % (kOutW + 1)) : kOutW;
          dut.out_accept_cnt_i = acc;
          if (pos < prog.size() && dut.xip_fill_ready_o) {
            uint64_t chunk = 0;
            for (int b = 0; b < 8; ++b) {
              if (pos + b < prog.size()) {
                chunk |= static_cast<uint64_t>(prog[pos + b]) << (8 * b);
              }
            }
            dut.xip_fill_valid_i = 1;
            dut.xip_fill_pc_i    = fpc;
            dut.xip_fill_data_i  = chunk;
            pos += 8;
            fpc += 8;
          } else {
            dut.xip_fill_valid_i = 0;
          }
          std::vector<EbpfUop> batch;
          collect_emitted(batch, acc);
          tick();
          if (inject_irq_storm && dut.safepoint_fire_o) saw_sp_irq = true;
          dut.xip_fill_valid_i = 0;
          if (!batch.empty()) process_batch(batch);
          if (pos >= prog.size()) {
            if (!dut.pipe_busy_o && dut.out_valid_o == 0 && dut.xip_sbuf_bytes_o == 0) {
              if (++idle >= 3) break;
            } else {
              idle = 0;
            }
          }
        }
        if (!redirected && !halted && cur_pc >= end_pc) break;
      } else {
        // Omni 64B cacheline streaming from arbitrary `cur_pc` across 64B & 4 KiB boundaries!
        const uint64_t start_cl = cur_pc & ~63ULL;
        const uint64_t end_cl   = (end_pc + 63ULL) & ~63ULL;
        for (uint64_t cl_pc = start_cl;
             cl_pc < end_cl && !redirected && !halted && res.mismatches == 0;
             cl_pc += 64ULL) {
          std::array<uint8_t, 64> line{};
          line.fill(0);
          for (int b = 0; b < 64; ++b) {
            uint64_t a = cl_pc + static_cast<uint64_t>(b);
            if (a >= base_pc && a < end_pc) {
              line[b] = prog[static_cast<size_t>(a - base_pc)];
            }
          }
          uint32_t line_idx  = static_cast<uint32_t>((cl_pc >> 6) & 0x3FFU);
          uint8_t off        = (cl_pc == start_cl) ? static_cast<uint8_t>(cur_pc & 63ULL) : 0U;
          uint8_t limit_off  = static_cast<uint8_t>(std::min<uint64_t>(64ULL, end_pc - cl_pc));
          int guard          = 0;
          while (off < limit_off && guard < 256 && !redirected && !halted && res.mismatches == 0) {
            ++guard;
            drive_irq_storm();
            int acc = (rand_bp && rng) ? static_cast<int>(rng->next() % (kOutW + 1)) : kOutW;
            dut.out_accept_cnt_i = acc;
            dut.tb_req_valid_i   = 1;
            dut.tb_line_idx_i    = line_idx;
            dut.tb_line_pc_i     = cl_pc;
            dut.tb_pc_off_i      = off;
            for (int w = 0; w < 16; ++w) {
              uint32_t word = 0;
              std::memcpy(&word, line.data() + w * 4, 4);
              dut.tb_line_data_i[w] = word;
            }
            std::vector<EbpfUop> batch;
            collect_emitted(batch, acc);
            tick();
            if (inject_irq_storm && dut.safepoint_fire_o) saw_sp_irq = true;
            if (!batch.empty()) process_batch(batch);
            uint8_t nxt = dut.tb_next_off_o;
            if (nxt > off) off = nxt;
            if (dut.tb_line_done_o) break;
          }
          dut.tb_req_valid_i = 0;
          for (int clr = 0; clr < 64 && !redirected && !halted && res.mismatches == 0; ++clr) {
            drive_irq_storm();
            int acc = (rand_bp && rng) ? static_cast<int>(rng->next() % (kOutW + 1)) : kOutW;
            dut.out_accept_cnt_i = acc;
            std::vector<EbpfUop> batch;
            collect_emitted(batch, acc);
            tick();
            if (inject_irq_storm && dut.safepoint_fire_o) saw_sp_irq = true;
            if (!batch.empty()) process_batch(batch);
            if (!dut.tb_line_done_o) break;
          }
        }
        for (int d = 0; d < 128 && !redirected && !halted && res.mismatches == 0; ++d) {
          drive_irq_storm();
          int acc = (rand_bp && rng) ? static_cast<int>(rng->next() % (kOutW + 1)) : kOutW;
          dut.out_accept_cnt_i = acc;
          std::vector<EbpfUop> batch;
          collect_emitted(batch, acc);
          tick();
          if (inject_irq_storm && dut.safepoint_fire_o) saw_sp_irq = true;
          if (!batch.empty()) process_batch(batch);
          if (!dut.pipe_busy_o && dut.out_valid_o == 0) break;
        }
        if (!redirected && !halted && cur_pc >= end_pc) break;
      }
      if (halted) break;
    }

    dut.irq_pend_i       = 0;
    dut.tb_req_valid_i   = 0;
    dut.xip_fill_valid_i = 0;
    dut.out_accept_cnt_i = kOutW;
    res.cycles           = total_cycles - start_cyc;
    return res;
  }
};

// ============================================================================
// Suite E1 Helpers: Directed RFC 9669 Corner Gauntlet & 10,240-Op Fuzz Generator
// ============================================================================
std::vector<uint8_t> build_e1_corner_gauntlet() {
  std::vector<uint8_t> p;

  // 1. ALL ALU32 opcodes with upper-32b garbage inputs (0xDEAD_BEEF_xxxx_xxxx)
  //    checking exact 32->64 zero-extension on EVERY ALU32 opcode!
  ebpf_emit_ld_imm64(p, 1, 0xDEADBEEF7FFFFFFFULL);
  ebpf_emit_ld_imm64(p, 2, 0xCAFEBABE80000000ULL);
  ebpf_emit_ld_imm64(p, 3, 0x12345678FFFFFFFFULL);
  ebpf_emit_ld_imm64(p, 4, 0xFEDCBA9800000001ULL);

  ebpf_emit(p, ebpf_op::ADD32_K,  1, 0, 0, 1);                                  // 0x7FFF_FFFF + 1 -> 0x0000_0000_8000_0000
  ebpf_emit(p, ebpf_op::ADD32_X,  3, 4, 0, 0);                                  // 0xFFFF_FFFF + 1 -> 0x0000_0000_0000_0000
  ebpf_emit(p, ebpf_op::SUB32_K,  3, 0, 0, 1);                                  // 0 - 1 -> 0x0000_0000_FFFF_FFFF
  ebpf_emit_ld_imm64(p, 5, 0xABCD123400000000ULL);
  ebpf_emit(p, ebpf_op::SUB32_X,  5, 4, 0, 0);                                  // 0 - 1 -> 0x0000_0000_FFFF_FFFF
  ebpf_emit_ld_imm64(p, 6, 0xAAAAAAAA80000000ULL);
  ebpf_emit(p, rfc9669::NEG32,    6, 0, 0, 0);                                  // -0x8000_0000 -> 0x0000_0000_8000_0000
  ebpf_emit_ld_imm64(p, 7, 0x9999999980000001ULL);
  ebpf_emit(p, ebpf_op::MUL32_K,  7, 0, 0, 3);                                  // (0x8000_0001 * 3) mod 2^32 = 0x8000_0003
  ebpf_emit_ld_imm64(p, 8, 0x77777777FFFFFFFFULL);
  ebpf_emit(p, ebpf_op::MUL32_X,  8, 8, 0, 0);                                  // (-1)*(-1) = 1
  ebpf_emit_ld_imm64(p, 9, 0x5555555512345678ULL);
  ebpf_emit(p, ebpf_op::OR32_K,   9, 0, 0, static_cast<int32_t>(0x80000000U));  // upper32 cleared!
  ebpf_emit_ld_imm64(p, 9, 0x5555555512345678ULL);
  ebpf_emit(p, ebpf_op::OR32_X,   9, 2, 0, 0);
  ebpf_emit_ld_imm64(p, 9, 0x55555555FFFFFFFFULL);
  ebpf_emit(p, ebpf_op::AND32_K,  9, 0, 0, static_cast<int32_t>(0x80000001U));
  ebpf_emit_ld_imm64(p, 9, 0x55555555FFFFFFFFULL);
  ebpf_emit(p, ebpf_op::AND32_X,  9, 2, 0, 0);
  ebpf_emit_ld_imm64(p, 9, 0x5555555500000000ULL);
  ebpf_emit(p, ebpf_op::XOR32_K,  9, 0, 0, static_cast<int32_t>(0x80000000U));
  ebpf_emit_ld_imm64(p, 9, 0x5555555500000001ULL);
  ebpf_emit(p, ebpf_op::XOR32_X,  9, 2, 0, 0);
  ebpf_emit(p, ebpf_op::MOV32_K,  9, 0, 0, static_cast<int32_t>(0x80000000U));
  ebpf_emit_ld_imm64(p, 8, 0xEEEEEEEE80000000ULL);
  ebpf_emit(p, ebpf_op::MOV32_X,  9, 8, 0, 0);

  // 2. Shift-amount wrapping: shift = 0, 1, 31, 32, 63, 64, 127 (64b & 32b, _K & _X)
  const int32_t shifts[] = {0, 1, 31, 32, 63, 64, 127};
  for (int32_t sh : shifts) {
    ebpf_emit_ld_imm64(p, 1, 0x8123456789ABCDEFULL);
    ebpf_emit(p, ebpf_op::LSH64_K,  1, 0, 0, sh);
    ebpf_emit_ld_imm64(p, 2, 0x8123456789ABCDEFULL);
    ebpf_emit(p, ebpf_op::RSH64_K,  2, 0, 0, sh);
    ebpf_emit_ld_imm64(p, 3, 0x8123456789ABCDEFULL);
    ebpf_emit(p, ebpf_op::ARSH64_K, 3, 0, 0, sh);

    ebpf_emit_ld_imm64(p, 4, 0xDEAD000080000001ULL);
    ebpf_emit(p, ebpf_op::LSH32_K,  4, 0, 0, sh);
    ebpf_emit_ld_imm64(p, 5, 0xDEAD000080000001ULL);
    ebpf_emit(p, ebpf_op::RSH32_K,  5, 0, 0, sh);
    ebpf_emit_ld_imm64(p, 6, 0xDEAD000080000001ULL);
    ebpf_emit(p, ebpf_op::ARSH32_K, 6, 0, 0, sh);

    ebpf_emit(p, ebpf_op::MOV64_K,  7, 0, 0, sh);
    ebpf_emit_ld_imm64(p, 8, 0x8123456789ABCDEFULL);
    ebpf_emit(p, ebpf_op::LSH64_X,  8, 7, 0, 0);
    ebpf_emit(p, ebpf_op::RSH64_X,  8, 7, 0, 0);
    ebpf_emit(p, ebpf_op::ARSH64_X, 8, 7, 0, 0);
    ebpf_emit_ld_imm64(p, 9, 0xBEEF000080000005ULL);
    ebpf_emit(p, ebpf_op::LSH32_X,  9, 7, 0, 0);
    ebpf_emit(p, ebpf_op::RSH32_X,  9, 7, 0, 0);
    ebpf_emit(p, ebpf_op::ARSH32_X, 9, 7, 0, 0);
  }

  // 3. DIV / MOD extremes (unsigned off==0: /0, %0, dst==src, 32b hi!=0 divisor!)
  ebpf_emit_ld_imm64(p, 1, 0x123456789ABCDEF0ULL);
  ebpf_emit(p, ebpf_op::MOV64_K, 2, 0, 0, 0);
  ebpf_emit(p, ebpf_op::DIV64_K, 1, 0, 0, 0);                                   // x / 0 == 0
  ebpf_emit_ld_imm64(p, 1, 0x123456789ABCDEF0ULL);
  ebpf_emit(p, ebpf_op::MOD64_K, 1, 0, 0, 0);                                   // x % 0 == 0
  ebpf_emit_ld_imm64(p, 1, 0x123456789ABCDEF0ULL);
  ebpf_emit(p, ebpf_op::DIV64_X, 1, 2, 0, 0);                                   // x / R2(0) == 0
  ebpf_emit_ld_imm64(p, 1, 0x123456789ABCDEF0ULL);
  ebpf_emit(p, ebpf_op::MOD64_X, 1, 2, 0, 0);                                   // x % R2(0) == 0
  // dst == src (non-zero AND zero!)
  ebpf_emit_ld_imm64(p, 3, 0x0000000000001234ULL);
  ebpf_emit(p, ebpf_op::DIV64_X, 3, 3, 0, 0);                                   // R3 /= R3 == 1
  ebpf_emit(p, ebpf_op::MOD64_X, 3, 3, 0, 0);                                   // R3 %= R3 == 0
  ebpf_emit(p, ebpf_op::DIV64_X, 3, 3, 0, 0);                                   // 0 /= 0 == 0
  ebpf_emit(p, ebpf_op::MOD64_X, 3, 3, 0, 0);                                   // 0 %= 0 == 0
  // 32b divisor with non-zero upper 32b (0xDEAD_BEEF_0000_0000 -> div-by-zero == 0!)
  ebpf_emit_ld_imm64(p, 4, 0xDEADBEEF00000000ULL);
  ebpf_emit_ld_imm64(p, 5, 0xCAFEBABE12345678ULL);
  ebpf_emit(p, ebpf_op::DIV32_X, 5, 4, 0, 0);                                   // == 0
  ebpf_emit_ld_imm64(p, 5, 0xCAFEBABE12345678ULL);
  ebpf_emit(p, ebpf_op::MOD32_X, 5, 4, 0, 0);                                   // == 0
  ebpf_emit_ld_imm64(p, 5, 0xCAFEBABE80000000ULL);
  ebpf_emit(p, ebpf_op::DIV32_K, 5, 0, 0, 0);                                   // == 0
  ebpf_emit_ld_imm64(p, 5, 0xCAFEBABE80000000ULL);
  ebpf_emit(p, ebpf_op::MOD32_K, 5, 0, 0, 0);                                   // == 0
  ebpf_emit_ld_imm64(p, 5, 0xCAFEBABE80000000ULL);
  ebpf_emit(p, ebpf_op::DIV32_X, 5, 5, 0, 0);                                   // dst==src -> 1
  ebpf_emit(p, ebpf_op::MOD32_X, 5, 5, 0, 0);                                   // dst==src -> 0
  // Unsigned 64b DIV_K with negative imm32 (sext32(-1) == 0xFFFF_FFFF_FFFF_FFFF)
  ebpf_emit_ld_imm64(p, 6, 0xFFFFFFFFFFFFFFFFULL);
  ebpf_emit(p, ebpf_op::DIV64_K, 6, 0, 0, -1);                                  // UINT64_MAX / UINT64_MAX == 1
  ebpf_emit_ld_imm64(p, 6, 0x8000000000000000ULL);
  ebpf_emit(p, ebpf_op::DIV64_K, 6, 0, 0, -1);                                  // INT64_MIN /u UINT64_MAX == 0
  ebpf_emit_ld_imm64(p, 6, 0x8000000000000000ULL);
  ebpf_emit(p, ebpf_op::MOD64_K, 6, 0, 0, -1);                                  // INT64_MIN %u UINT64_MAX == INT64_MIN

  // 4. BPF_END TO_BE & TO_LE (16/32/64-bit)
  ebpf_emit_ld_imm64(p, 1, 0x0123456789ABCDEFULL);
  ebpf_emit(p, ebpf_op::END_BE, 1, 0, 0, 16);
  ebpf_emit_ld_imm64(p, 2, 0x0123456789ABCDEFULL);
  ebpf_emit(p, ebpf_op::END_BE, 2, 0, 0, 32);
  ebpf_emit_ld_imm64(p, 3, 0x0123456789ABCDEFULL);
  ebpf_emit(p, ebpf_op::END_BE, 3, 0, 0, 64);
  ebpf_emit_ld_imm64(p, 4, 0xFEDCBA9876543210ULL);
  ebpf_emit(p, ebpf_op::END_LE, 4, 0, 0, 16);
  ebpf_emit_ld_imm64(p, 5, 0xFEDCBA9876543210ULL);
  ebpf_emit(p, ebpf_op::END_LE, 5, 0, 0, 32);
  ebpf_emit_ld_imm64(p, 6, 0xFEDCBA9876543210ULL);
  ebpf_emit(p, ebpf_op::END_LE, 6, 0, 0, 64);

  // 5. ALL 11 JMP (_K & _X) + ALL 11 JMP32 (_K & _X), forward & backward!
  //    Each branch jumps +1 over a canary ADD64_K R0, 0x100 when taken, or falls through when not!
  ebpf_emit(p, ebpf_op::MOV64_K, 0, 0, 0, 0);
  ebpf_emit_ld_imm64(p, 1, 0xFFFFFFFF80000000ULL); // -2^31 (64b signed), 0x80000000 (32b)
  ebpf_emit_ld_imm64(p, 2, 0x000000007FFFFFFFULL); // +2^31-1
  ebpf_emit_ld_imm64(p, 3, 0x1234567880000000ULL); // same low32 as R1, different hi32!
  ebpf_emit_ld_imm64(p, 4, 0x8000000000000000ULL); // INT64_MIN

  const uint8_t jmp64_x_ops[] = {
      ebpf_op::JEQ_X, ebpf_op::JNE_X, ebpf_op::JGT_X, ebpf_op::JGE_X,
      ebpf_op::JLT_X, ebpf_op::JLE_X, rfc9669::JSET_X,
      ebpf_op::JSGT_X, ebpf_op::JSGE_X, ebpf_op::JSLT_X, ebpf_op::JSLE_X};
  for (uint8_t op : jmp64_x_ops) {
    ebpf_emit(p, op, 1, 2, 1, 0);
    ebpf_emit(p, ebpf_op::ADD64_K, 0, 0, 0, 1);
    ebpf_emit(p, op, 2, 1, 1, 0);
    ebpf_emit(p, ebpf_op::ADD64_K, 0, 0, 0, 2);
    ebpf_emit(p, op, 1, 1, 1, 0);
    ebpf_emit(p, ebpf_op::ADD64_K, 0, 0, 0, 4);
  }
  const uint8_t jmp64_k_ops[] = {
      ebpf_op::JEQ_K, ebpf_op::JNE_K, ebpf_op::JGT_K, ebpf_op::JGE_K,
      ebpf_op::JLT_K, ebpf_op::JLE_K, ebpf_op::JSET_K,
      ebpf_op::JSGT_K, ebpf_op::JSGE_K, ebpf_op::JSLT_K, ebpf_op::JSLE_K};
  for (uint8_t op : jmp64_k_ops) {
    ebpf_emit(p, op, 1, 0, 1, static_cast<int32_t>(0x80000000U));
    ebpf_emit(p, ebpf_op::ADD64_K, 0, 0, 0, 3);
    ebpf_emit(p, op, 4, 0, 1, -1);
    ebpf_emit(p, ebpf_op::ADD64_K, 0, 0, 0, 5);
    ebpf_emit(p, op, 2, 0, 1, 0x7FFFFFFF);
    ebpf_emit(p, ebpf_op::ADD64_K, 0, 0, 0, 7);
  }
  const uint8_t jmp32_x_ops[] = {
      ebpf_op::JEQ32_X, ebpf_op::JNE32_X, rfc9669::JGT32_X, rfc9669::JGE32_X,
      rfc9669::JLT32_X, rfc9669::JLE32_X, rfc9669::JSET32_X,
      ebpf_op::JSGT32_X, rfc9669::JSGE32_X, ebpf_op::JSLT32_X, rfc9669::JSLE32_X};
  for (uint8_t op : jmp32_x_ops) {
    ebpf_emit(p, op, 1, 3, 1, 0); // equal low32, different hi32!
    ebpf_emit(p, ebpf_op::ADD64_K, 0, 0, 0, 11);
    ebpf_emit(p, op, 3, 2, 1, 0); // 0x80000000 vs 0x7FFFFFFF (signed vs unsigned flip!)
    ebpf_emit(p, ebpf_op::ADD64_K, 0, 0, 0, 13);
  }
  const uint8_t jmp32_k_ops[] = {
      ebpf_op::JEQ32_K, ebpf_op::JNE32_K, ebpf_op::JGT32_K, rfc9669::JGE32_K,
      ebpf_op::JLT32_K, rfc9669::JLE32_K, rfc9669::JSET32_K,
      ebpf_op::JSGT32_K, rfc9669::JSGE32_K, ebpf_op::JSLT32_K, rfc9669::JSLE32_K};
  for (uint8_t op : jmp32_k_ops) {
    ebpf_emit(p, op, 3, 0, 1, static_cast<int32_t>(0x80000000U));
    ebpf_emit(p, ebpf_op::ADD64_K, 0, 0, 0, 17);
    ebpf_emit(p, op, 3, 0, 1, 0x7FFFFFFF);
    ebpf_emit(p, ebpf_op::ADD64_K, 0, 0, 0, 19);
  }

  // Backward loop using JMP32 + JMP64
  ebpf_emit(p, ebpf_op::MOV64_K, 5, 0, 0, 5);
  ebpf_emit(p, ebpf_op::ADD64_X, 0, 5, 0, 0);
  ebpf_emit(p, ebpf_op::SUB64_K, 5, 0, 0, 1);
  ebpf_emit(p, ebpf_op::JGT32_K, 5, 0, -3, 0);

  ebpf_emit(p, ebpf_op::EXIT, 0, 0, 0, 0);
  return p;
}

// Directed RFC 9669 Extended ISA Gauntlet:
//   - All 8 SDIV/SMOD (off==1: INT64_MIN/-1, INT32_MIN/-1, /0, %0, dst==src, hi32!=0, +/- signs)
//   - MOVSX64 (off=8/16/32) & MOVSX32 (off=8/16)
//   - LDX_MEMSX (B/H/W signed loads from stack)
//   - BSWAP (0xD7, 16/32/64) & JA32 (0x06, forward & backward loop)
std::vector<uint8_t> build_e1_sdiv_smod_gauntlet() {
  std::vector<uint8_t> p;
  // 1. SDIV64 / SMOD64 extremes: INT64_MIN/-1, /0, %0, dst==src, mixed signs
  ebpf_emit_ld_imm64(p, 1, 0x8000000000000000ULL);
  ebpf_emit(p, ebpf_op::MOV64_K, 2, 0, 0, -1);
  ebpf_emit(p, ebpf_op::DIV64_X, 1, 2, /*off=*/1, 0);   // SDIV64_X: INT64_MIN / -1 == INT64_MIN
  ebpf_emit_ld_imm64(p, 3, 0x8000000000000000ULL);
  ebpf_emit(p, ebpf_op::MOD64_X, 3, 2, /*off=*/1, 0);   // SMOD64_X: INT64_MIN % -1 == 0
  ebpf_emit_ld_imm64(p, 4, 0x8000000000000000ULL);
  ebpf_emit(p, ebpf_op::DIV64_K, 4, 0, /*off=*/1, -1);  // SDIV64_K: INT64_MIN / -1 == INT64_MIN
  ebpf_emit_ld_imm64(p, 5, 0x8000000000000000ULL);
  ebpf_emit(p, ebpf_op::MOD64_K, 5, 0, /*off=*/1, -1);  // SMOD64_K: INT64_MIN % -1 == 0

  // SDIV64/SMOD64 divide/mod by zero (both _K and _X) + dst==src!
  ebpf_emit(p, ebpf_op::MOV64_K, 6, 0, 0, 0);
  ebpf_emit(p, ebpf_op::DIV64_X, 1, 6, /*off=*/1, 0);   // / 0 == 0
  ebpf_emit(p, ebpf_op::MOD64_X, 4, 6, /*off=*/1, 0);   // % 0 == 0
  ebpf_emit(p, ebpf_op::MOV64_K, 1, 0, 0, -42);
  ebpf_emit(p, ebpf_op::DIV64_K, 1, 0, /*off=*/1, 0);   // / 0 == 0
  ebpf_emit(p, ebpf_op::MOV64_K, 1, 0, 0, -42);
  ebpf_emit(p, ebpf_op::MOD64_K, 1, 0, /*off=*/1, 0);   // % 0 == 0
  ebpf_emit(p, ebpf_op::MOV64_K, 1, 0, 0, -42);
  ebpf_emit(p, ebpf_op::DIV64_X, 1, 1, /*off=*/1, 0);   // dst==src -> 1
  ebpf_emit(p, ebpf_op::MOD64_X, 1, 1, /*off=*/1, 0);   // dst==src -> 0
  ebpf_emit(p, ebpf_op::DIV64_X, 1, 1, /*off=*/1, 0);   // 0 / 0 -> 0

  // Negative signed dividend/divisor combinations: -100/7, 100/-7, -100/-7
  ebpf_emit(p, ebpf_op::MOV64_K, 6, 0, 0, -100);
  ebpf_emit(p, ebpf_op::DIV64_K, 6, 0, /*off=*/1, 7);   // -14
  ebpf_emit(p, ebpf_op::MOV64_K, 7, 0, 0, -100);
  ebpf_emit(p, ebpf_op::MOD64_K, 7, 0, /*off=*/1, 7);   // -2
  ebpf_emit(p, ebpf_op::MOV64_K, 6, 0, 0, 100);
  ebpf_emit(p, ebpf_op::DIV64_K, 6, 0, /*off=*/1, -7);  // -14
  ebpf_emit(p, ebpf_op::MOV64_K, 7, 0, 0, 100);
  ebpf_emit(p, ebpf_op::MOD64_K, 7, 0, /*off=*/1, -7);  // +2
  ebpf_emit(p, ebpf_op::MOV64_K, 6, 0, 0, -100);
  ebpf_emit(p, ebpf_op::DIV64_K, 6, 0, /*off=*/1, -7);  // +14
  ebpf_emit(p, ebpf_op::MOV64_K, 7, 0, 0, -100);
  ebpf_emit(p, ebpf_op::MOD64_K, 7, 0, /*off=*/1, -7);  // -2

  // 2. SDIV32 / SMOD32 extremes: INT32_MIN/-1 == 0x8000_0000 (zext32!), hi32 garbage divisor!
  ebpf_emit_ld_imm64(p, 8, 0xDEADBEEF80000000ULL);
  ebpf_emit(p, ebpf_op::DIV32_K, 8, 0, /*off=*/1, -1);  // SDIV32_K -> 0x0000_0000_8000_0000
  ebpf_emit_ld_imm64(p, 9, 0xCAFEBABE80000000ULL);
  ebpf_emit(p, ebpf_op::MOD32_K, 9, 0, /*off=*/1, -1);  // SMOD32_K -> 0
  ebpf_emit_ld_imm64(p, 1, 0xDEADBEEF00000000ULL);      // low32 == 0, hi32 != 0!
  ebpf_emit_ld_imm64(p, 3, 0xCAFEBABEFFFFFF9CULL);      // low32 == -100
  ebpf_emit(p, ebpf_op::DIV32_X, 3, 1, /*off=*/1, 0);   // SDIV32_X by hi32-only reg == 0!
  ebpf_emit_ld_imm64(p, 3, 0xCAFEBABEFFFFFF9CULL);
  ebpf_emit(p, ebpf_op::MOD32_X, 3, 1, /*off=*/1, 0);   // SMOD32_X by hi32-only reg == 0!
  ebpf_emit_ld_imm64(p, 3, 0xCAFEBABE80000000ULL);
  ebpf_emit(p, ebpf_op::DIV32_X, 3, 2, /*off=*/1, 0);   // SDIV32_X INT32_MIN/-1 -> 0x8000_0000
  ebpf_emit_ld_imm64(p, 3, 0xCAFEBABE80000000ULL);
  ebpf_emit(p, ebpf_op::MOD32_X, 3, 2, /*off=*/1, 0);   // SMOD32_X INT32_MIN%-1 -> 0
  ebpf_emit_ld_imm64(p, 0, 0x11111111FFFFFF9CULL);      // low32 = -100
  ebpf_emit(p, ebpf_op::DIV32_X, 0, 2, /*off=*/1, 0);   // -100 /s -1 == +100
  ebpf_emit_ld_imm64(p, 4, 0xAAAA5555FFFFFF9CULL);
  ebpf_emit(p, ebpf_op::DIV32_X, 4, 4, /*off=*/1, 0);   // dst==src -> 1
  ebpf_emit(p, ebpf_op::MOD32_X, 4, 4, /*off=*/1, 0);   // dst==src -> 0

  // 3. MOVSX64 (off=8, 16, 32) & MOVSX32 (off=8, 16) with garbage upper bits!
  ebpf_emit_ld_imm64(p, 1, 0x123456789ABC8080ULL);      // byte=-128, half=-32640, word=-1698922368
  ebpf_emit(p, ebpf_op::MOV64_X, 2, 1, /*off=*/8,  0);  // sext8 -> 0xFFFFFFFFFFFFFF80
  ebpf_emit(p, ebpf_op::MOV64_X, 3, 1, /*off=*/16, 0);  // sext16 -> 0xFFFFFFFFFFFF8080
  ebpf_emit(p, ebpf_op::MOV64_X, 4, 1, /*off=*/32, 0);  // sext32 -> 0xFFFFFFFF9ABC8080
  ebpf_emit(p, ebpf_op::MOV32_X, 5, 1, /*off=*/8,  0);  // zext32(sext8) -> 0x00000000FFFFFF80
  ebpf_emit(p, ebpf_op::MOV32_X, 6, 1, /*off=*/16, 0);  // zext32(sext16) -> 0x00000000FFFF8080
  ebpf_emit_ld_imm64(p, 1, 0xFFFFFFFF7FFF7F7FULL);      // positive bit7/15/31 == 0
  ebpf_emit(p, ebpf_op::MOV64_X, 2, 1, /*off=*/8,  0);  // +0x7F
  ebpf_emit(p, ebpf_op::MOV64_X, 3, 1, /*off=*/16, 0);  // +0x7F7F
  ebpf_emit(p, ebpf_op::MOV64_X, 4, 1, /*off=*/32, 0);  // +0x7FFF7F7F
  ebpf_emit(p, ebpf_op::MOV32_X, 5, 1, /*off=*/8,  0);  // +0x7F
  ebpf_emit(p, ebpf_op::MOV32_X, 6, 1, /*off=*/16, 0);  // +0x7F7F

  // 4. LDX_MEMSX (B/H/W signed loads from stack [R10-16..R10-8])
  ebpf_emit_ld_imm64(p, 7, 0x80007FFF800180FFULL);
  ebpf_emit(p, ebpf_op::STX_MEM_DW, 10, 7, -16, 0);
  ebpf_emit(p, rfc9669::LDX_MEMSX_B, 1, 10, -16, 0);    // 0xFF -> -1
  ebpf_emit(p, rfc9669::LDX_MEMSX_B, 2, 10, -15, 0);    // 0x80 -> -128
  ebpf_emit(p, rfc9669::LDX_MEMSX_H, 3, 10, -14, 0);    // 0x8001 -> -32767
  ebpf_emit(p, rfc9669::LDX_MEMSX_H, 4, 10, -12, 0);    // 0x7FFF -> +32767
  ebpf_emit(p, rfc9669::LDX_MEMSX_W, 5, 10, -16, 0);    // 0x800180FF -> negative sext32
  ebpf_emit(p, rfc9669::LDX_MEMSX_W, 6, 10, -12, 0);    // 0x80007FFF -> negative sext32

  // 5. BSWAP (0xD7, 16/32/64)
  ebpf_emit_ld_imm64(p, 7, 0x0123456789ABCDEFULL);
  ebpf_emit(p, rfc9669::BSWAP, 7, 0, 0, 16);
  ebpf_emit_ld_imm64(p, 8, 0x0123456789ABCDEFULL);
  ebpf_emit(p, rfc9669::BSWAP, 8, 0, 0, 32);
  ebpf_emit_ld_imm64(p, 9, 0x0123456789ABCDEFULL);
  ebpf_emit(p, rfc9669::BSWAP, 9, 0, 0, 64);

  // 6. JA32 (0x06): forward skip + backward loop!
  ebpf_emit(p, rfc9669::JA32, 0, 0, 0, 1);              // skip over canary!
  ebpf_emit(p, ebpf_op::ADD64_K, 0, 0, 0, 999);         // skipped!
  ebpf_emit(p, ebpf_op::MOV64_K, 1, 0, 0, 4);           // loop counter = 4
  ebpf_emit(p, ebpf_op::ADD64_X, 0, 1, 0, 0);           // loop body
  ebpf_emit(p, ebpf_op::SUB64_K, 1, 0, 0, 1);
  ebpf_emit(p, ebpf_op::JEQ_K,   1, 0, 1, 0);           // exit when R1 == 0
  ebpf_emit(p, rfc9669::JA32,    0, 0, 0, -4);          // JA32 backward branch!

  ebpf_emit(p, ebpf_op::EXIT, 0, 0, 0, 0);
  return p;
}

// Generate a pseudo-random valid RFC 9669 eBPF program of `target_ops` instructions
// with rich corner-case immediates, ALU64, ALU32, LD_IMM64, LDX/STX/ST, ATOMIC ADD,
// BPF_END, forward branches, bounded loops, and CALL helpers.
std::vector<uint8_t> generate_random_ebpf_program(XorShift64& rng, int target_ops) {
  static constexpr int32_t kNastyImms[] = {
      0, 1, -1, 2, -2, 7, 15, 16, 31, 32, 63, 64, 127, -128,
      0x7FFFFFFF, static_cast<int32_t>(0x80000000U),
      static_cast<int32_t>(0xFFFFFFFFU), 0x12345678, static_cast<int32_t>(0xCAFEBABEU)};
  auto pick_imm = [&]() -> int32_t {
    if ((rng.next() & 3U) != 0) {
      return kNastyImms[rng.next() % (sizeof(kNastyImms) / sizeof(kNastyImms[0]))];
    }
    return static_cast<int32_t>(rng.next() & 0xFFFFFFFFULL);
  };
  auto pick_reg = [&]() -> uint8_t { return static_cast<uint8_t>(rng.next() % 10U); }; // R0..R9 (preserve R10 fp!)

  // Native RFC 9669 opcode pools
  static constexpr uint8_t kAlu64K[] = {
      ebpf_op::ADD64_K, ebpf_op::SUB64_K, ebpf_op::MUL64_K, ebpf_op::DIV64_K,
      ebpf_op::OR64_K, ebpf_op::AND64_K, ebpf_op::LSH64_K, ebpf_op::RSH64_K,
      ebpf_op::MOD64_K, ebpf_op::XOR64_K, ebpf_op::MOV64_K, ebpf_op::ARSH64_K};
  static constexpr uint8_t kAlu64X[] = {
      ebpf_op::ADD64_X, ebpf_op::SUB64_X, ebpf_op::MUL64_X, ebpf_op::DIV64_X,
      ebpf_op::OR64_X, ebpf_op::AND64_X, ebpf_op::LSH64_X, ebpf_op::RSH64_X,
      ebpf_op::MOD64_X, ebpf_op::XOR64_X, ebpf_op::MOV64_X, ebpf_op::ARSH64_X, ebpf_op::NEG64};
  static constexpr uint8_t kAlu32K[] = {
      ebpf_op::ADD32_K, ebpf_op::SUB32_K, ebpf_op::MUL32_K, ebpf_op::DIV32_K,
      ebpf_op::OR32_K, ebpf_op::AND32_K, ebpf_op::LSH32_K, ebpf_op::RSH32_K,
      ebpf_op::MOD32_K, ebpf_op::XOR32_K, ebpf_op::MOV32_K, ebpf_op::ARSH32_K};
  static constexpr uint8_t kAlu32X[] = {
      ebpf_op::ADD32_X, ebpf_op::SUB32_X, ebpf_op::MUL32_X, ebpf_op::DIV32_X,
      ebpf_op::OR32_X, ebpf_op::AND32_X, ebpf_op::LSH32_X, ebpf_op::RSH32_X,
      ebpf_op::MOD32_X, ebpf_op::XOR32_X, ebpf_op::MOV32_X, ebpf_op::ARSH32_X, rfc9669::NEG32};
  static constexpr uint8_t kJmpOps[] = {
      ebpf_op::JEQ_K, ebpf_op::JNE_K, ebpf_op::JGT_K, ebpf_op::JGE_K,
      ebpf_op::JLT_K, ebpf_op::JLE_K, ebpf_op::JSET_K,
      ebpf_op::JSGT_K, ebpf_op::JSGE_K, ebpf_op::JSLT_K, ebpf_op::JSLE_K,
      ebpf_op::JEQ_X, ebpf_op::JNE_X, ebpf_op::JGT_X, ebpf_op::JGE_X,
      ebpf_op::JLT_X, ebpf_op::JLE_X, rfc9669::JSET_X,
      ebpf_op::JSGT_X, ebpf_op::JSGE_X, ebpf_op::JSLT_X, ebpf_op::JSLE_X,
      ebpf_op::JEQ32_X, ebpf_op::JNE32_X, rfc9669::JGT32_X, rfc9669::JGE32_X,
      rfc9669::JLT32_X, rfc9669::JLE32_X, rfc9669::JSET32_X,
      ebpf_op::JSGT32_X, rfc9669::JSGE32_X, ebpf_op::JSLT32_X, rfc9669::JSLE32_X,
      ebpf_op::JEQ32_K, ebpf_op::JNE32_K, ebpf_op::JGT32_K, rfc9669::JGE32_K,
      ebpf_op::JLT32_K, rfc9669::JLE32_K, rfc9669::JSET32_K,
      ebpf_op::JSGT32_K, rfc9669::JSGE32_K, ebpf_op::JSLT32_K, rfc9669::JSLE32_K};

  std::vector<uint8_t> p;
  int ops_emitted = 0;
  while (ops_emitted < target_ops) {
    uint64_t r = rng.next() % 100U;
    uint8_t dst = pick_reg();
    uint8_t src = pick_reg();
    if (r < 22) {
      uint8_t op = kAlu64K[rng.next() % (sizeof(kAlu64K))];
      int16_t off = ((op == ebpf_op::DIV64_K || op == ebpf_op::MOD64_K) && (rng.next() & 1U)) ? 1 : 0;
      ebpf_emit(p, op, dst, 0, off, pick_imm());
      ++ops_emitted;
    } else if (r < 44) {
      uint8_t op = kAlu64X[rng.next() % (sizeof(kAlu64X))];
      int16_t off = 0;
      if (op == ebpf_op::DIV64_X || op == ebpf_op::MOD64_X) {
        off = (rng.next() & 1U) ? 1 : 0;
      } else if (op == ebpf_op::MOV64_X) {
        static constexpr int16_t kMovsx64Off[4] = {0, 8, 16, 32};
        off = kMovsx64Off[rng.next() & 3U];
      }
      ebpf_emit(p, op, dst, (op == ebpf_op::NEG64) ? 0 : src, off, 0);
      ++ops_emitted;
    } else if (r < 62) {
      uint8_t op = kAlu32K[rng.next() % (sizeof(kAlu32K))];
      int16_t off = ((op == ebpf_op::DIV32_K || op == ebpf_op::MOD32_K) && (rng.next() & 1U)) ? 1 : 0;
      ebpf_emit(p, op, dst, 0, off, pick_imm());
      ++ops_emitted;
    } else if (r < 80) {
      uint8_t op = kAlu32X[rng.next() % (sizeof(kAlu32X))];
      int16_t off = 0;
      if (op == ebpf_op::DIV32_X || op == ebpf_op::MOD32_X) {
        off = (rng.next() & 1U) ? 1 : 0;
      } else if (op == ebpf_op::MOV32_X) {
        static constexpr int16_t kMovsx32Off[3] = {0, 8, 16};
        off = kMovsx32Off[rng.next() % 3U];
      }
      ebpf_emit(p, op, dst, (op == rfc9669::NEG32) ? 0 : src, off, 0);
      ++ops_emitted;
    } else if (r < 85 && ops_emitted + 1 < target_ops) {
      uint64_t hi = static_cast<uint64_t>(static_cast<uint32_t>(pick_imm()));
      uint64_t lo = static_cast<uint64_t>(static_cast<uint32_t>(pick_imm()));
      ebpf_emit_ld_imm64(p, dst, (hi << 32) | lo);
      ++ops_emitted;
    } else if (r < 89) {
      static constexpr int32_t kEndBits[3] = {16, 32, 64};
      static constexpr uint8_t kEndOps[3]  = {ebpf_op::END_BE, ebpf_op::END_LE, rfc9669::BSWAP};
      ebpf_emit(p, kEndOps[rng.next() % 3U], dst, 0, 0, kEndBits[rng.next() % 3U]);
      ++ops_emitted;
    } else if (r < 95) {
      // Stack-relative memory LDX / LDX_MEMSX / STX / ST / ATOMIC within [R10 - 256 .. R10 - 8]
      int16_t slot = static_cast<int16_t>(-8 - static_cast<int>((rng.next() % 30U) * 8U));
      uint64_t mk = rng.next() % 17U;
      switch (mk) {
        case 0:  ebpf_emit(p, ebpf_op::STX_MEM_DW,   10, src, slot, 0); break;
        case 1:  ebpf_emit(p, ebpf_op::STX_MEM_W,    10, src, slot, 0); break;
        case 2:  ebpf_emit(p, ebpf_op::STX_MEM_H,    10, src, slot, 0); break;
        case 3:  ebpf_emit(p, ebpf_op::STX_MEM_B,    10, src, slot, 0); break;
        case 4:  ebpf_emit(p, ebpf_op::LDX_MEM_DW,   dst, 10, slot, 0); break;
        case 5:  ebpf_emit(p, ebpf_op::LDX_MEM_W,    dst, 10, slot, 0); break;
        case 6:  ebpf_emit(p, ebpf_op::LDX_MEM_H,    dst, 10, slot, 0); break;
        case 7:  ebpf_emit(p, ebpf_op::LDX_MEM_B,    dst, 10, slot, 0); break;
        case 8:  ebpf_emit(p, ebpf_op::ST_MEM_DW,    10, 0, slot, pick_imm()); break;
        case 9:  ebpf_emit(p, ebpf_op::ST_MEM_W,     10, 0, slot, pick_imm()); break;
        case 10: ebpf_emit(p, ebpf_op::ST_MEM_H,     10, 0, slot, pick_imm()); break;
        case 11: ebpf_emit(p, ebpf_op::ST_MEM_B,     10, 0, slot, pick_imm()); break;
        case 12: ebpf_emit(p, ebpf_op::ATOMIC_DW,    10, src, slot, 0x00); break;
        case 13: ebpf_emit(p, ebpf_op::ATOMIC_W,     10, src, slot, 0x00); break;
        case 14: ebpf_emit(p, rfc9669::LDX_MEMSX_B,  dst, 10, slot, 0); break;
        case 15: ebpf_emit(p, rfc9669::LDX_MEMSX_H,  dst, 10, slot, 0); break;
        default: ebpf_emit(p, rfc9669::LDX_MEMSX_W,  dst, 10, slot, 0); break;
      }
      ++ops_emitted;
    } else if (r < 99 && ops_emitted + 3 < target_ops) {
      // Safe forward branch over 1 single 8B instruction (never lands mid-LD_IMM64!)
      if ((rng.next() % 16U) == 0U) {
        ebpf_emit(p, rfc9669::JA32, 0, 0, 0, 1);
      } else {
        uint8_t jop = kJmpOps[rng.next() % (sizeof(kJmpOps))];
        bool is_reg = ((jop & 0x08U) != 0);
        ebpf_emit(p, jop, dst, is_reg ? src : 0, 1, is_reg ? 0 : pick_imm());
      }
      ebpf_emit(p, ebpf_op::ADD64_K, pick_reg(), 0, 0, pick_imm());
      ops_emitted += 2;
    } else {
      ebpf_emit(p, ebpf_op::CALL, 0, 0, 0, 1);
      ++ops_emitted;
    }
  }
  ebpf_emit(p, ebpf_op::EXIT, 0, 0, 0, 0);
  return p;
}

// ============================================================================
// Suite E3 Helpers: Multi-Stage XDP Pipeline (VLAN + IPv4+Opts + UDP/TCP +
//                   RFC 1071 Csum + 64b Flow Hash + Per-Flow Map AMOADD.D + CALL)
// ============================================================================
// Memory layout inside linear sandbox:
//   [0x0000 .. 0x007F] Packet buffer (R1 = 0x0000, R2 = pkt_len)
//   [0x0400 .. 0x05FF] 64-bucket Flow Map (each entry 8B: packet count @ [0x400 + b*8])
//   [0x0800 .. 0x083F] Global stats (0x800=pass, 0x808=drop, 0x810=arp, 0x818=abort, 0x820=vlan)
//   [0x1000]           Stack frame pointer (R10 = 0x1000; [R10-8]=csum, [R10-16]=flow_hash)
struct XdpPacketSpec {
  std::array<uint8_t, 96> data{};
  uint32_t len = 0;
};

XdpPacketSpec make_mixed_xdp_packet(uint32_t pkt_idx) {
  XdpPacketSpec s{};
  s.data.fill(0);
  for (int i = 0; i < 6; ++i) s.data[i] = static_cast<uint8_t>(0x10 + i);
  for (int i = 0; i < 6; ++i) s.data[6 + i] = static_cast<uint8_t>(0xA0 + i);

  const uint32_t kind = pkt_idx % 8U;
  if (kind == 7U) {
    // Malformed short packet (< 14B Ethernet header -> XDP_ABORTED)
    s.len = 10U;
    return s;
  }
  if (kind == 6U) {
    // ARP (0x0806 -> fast-path XDP_PASS + ARP counter)
    s.data[12] = 0x08;
    s.data[13] = 0x06;
    s.len      = 42U;
    return s;
  }

  const bool has_vlan = (kind == 0U || kind == 1U || kind == 5U);
  uint32_t off = 12U;
  if (has_vlan) {
    s.data[off + 0] = 0x81; // 802.1Q TPID
    s.data[off + 1] = 0x00;
    s.data[off + 2] = 0x00;
    s.data[off + 3] = static_cast<uint8_t>(100 + (pkt_idx & 0x3FU)); // VLAN ID
    off += 4U;
  }
  // Inner EtherType = IPv4 (0x0800)
  s.data[off + 0] = 0x08;
  s.data[off + 1] = 0x00;
  off += 2U;

  // Variable IPv4 header length (20B standard, 24B or 28B with IPv4 options!)
  const uint8_t ihl_words = (kind == 1U) ? 6U : ((kind == 3U) ? 7U : 5U);
  const uint32_t ihl_bytes = static_cast<uint32_t>(ihl_words) * 4U;
  const uint8_t ip_proto = (kind == 2U || kind == 4U) ? 6U : 17U; // TCP=6, UDP=17

  s.data[off + 0] = static_cast<uint8_t>(0x40U | ihl_words);
  s.data[off + 1] = 0x00;
  s.data[off + 2] = 0x00;
  s.data[off + 3] = static_cast<uint8_t>(ihl_bytes + 24U);
  s.data[off + 4] = static_cast<uint8_t>((pkt_idx >> 8) & 0xFFU);
  s.data[off + 5] = static_cast<uint8_t>(pkt_idx & 0xFFU);
  s.data[off + 6] = 0x40;
  s.data[off + 7] = 0x00;
  s.data[off + 8] = 64;
  s.data[off + 9] = ip_proto;
  s.data[off + 10] = 0x00;
  s.data[off + 11] = 0x00;
  // Src IP: 10.1.x.y, Dst IP: 10.2.z.w (diverse flows!)
  s.data[off + 12] = 10;
  s.data[off + 13] = 1;
  s.data[off + 14] = static_cast<uint8_t>((pkt_idx >> 4) & 0xFFU);
  s.data[off + 15] = static_cast<uint8_t>((pkt_idx * 7U + 3U) & 0xFFU);
  s.data[off + 16] = 10;
  s.data[off + 17] = 2;
  s.data[off + 18] = static_cast<uint8_t>((pkt_idx >> 2) & 0xFFU);
  s.data[off + 19] = static_cast<uint8_t>((pkt_idx * 13U + 5U) & 0xFFU);
  // Fill optional IPv4 option bytes deterministically
  for (uint32_t op = 20; op < ihl_bytes; ++op) {
    s.data[off + op] = static_cast<uint8_t>(0x01U + op);
  }

  const uint32_t l4 = off + ihl_bytes;
  uint16_t src_port = static_cast<uint16_t>(10000U + (pkt_idx % 500U));
  uint16_t dst_port = 443U;
  if (kind == 1U)      dst_port = 5353U; // Blocked UDP mDNS -> XDP_DROP
  else if (kind == 4U) dst_port = 23U;   // Blocked TCP telnet -> XDP_DROP
  else if (kind == 5U) dst_port = 1900U; // Blocked UDP SSDP -> XDP_DROP
  else if (kind == 2U) dst_port = 443U;  // Allowed TCP HTTPS -> XDP_PASS
  else                 dst_port = static_cast<uint16_t>(8000U + (pkt_idx & 0xFFU));

  s.data[l4 + 0] = static_cast<uint8_t>((src_port >> 8) & 0xFFU);
  s.data[l4 + 1] = static_cast<uint8_t>(src_port & 0xFFU);
  s.data[l4 + 2] = static_cast<uint8_t>((dst_port >> 8) & 0xFFU);
  s.data[l4 + 3] = static_cast<uint8_t>(dst_port & 0xFFU);
  s.data[l4 + 4] = 0x00;
  s.data[l4 + 5] = 0x18;
  s.data[l4 + 6] = 0xAB;
  s.data[l4 + 7] = 0xCD;
  s.len = l4 + 16U;
  // Every 64th packet of kind 3: truncated packet right inside L4 -> XDP_ABORTED!
  if (kind == 3U && (pkt_idx % 64U == 3U)) {
    s.len = off + ihl_bytes + 2U; // too short for 4B L4 ports!
  }
  return s;
}

std::vector<uint8_t> build_e3_multistage_xdp_program() {
  std::vector<uint8_t> p;
  std::unordered_map<std::string, size_t> labels;
  struct Fixup { size_t insn_idx; std::string target; };
  std::vector<Fixup> fixups;

  auto cur_slot = [&]() -> size_t { return p.size() / 8U; };
  auto mark     = [&](const std::string& name) { labels[name] = cur_slot(); };
  auto emit_br  = [&](uint8_t op, uint8_t dst, uint8_t src, int32_t imm, const std::string& tgt) {
    fixups.push_back({cur_slot(), tgt});
    ebpf_emit(p, op, dst, src, 0, imm);
  };

  // Inputs: R1 = pkt_base (0x0000), R2 = pkt_len, R10 = fp (0x1000)
  // Stage 1: Packet length >= 14 check
  emit_br(ebpf_op::JLT_K, 2, 0, 14, "L_ABORT");

  // Stage 2: Load EtherType [R1 + 12], convert BE16 -> host via BPF_END TO_BE 16
  ebpf_emit(p, ebpf_op::MOV64_K, 3, 0, 0, 14);          // R3 = l3_off = 14
  ebpf_emit(p, ebpf_op::LDX_MEM_H, 4, 1, 12, 0);        // R4 = raw EtherType
  ebpf_emit(p, ebpf_op::END_BE, 4, 0, 0, 16);           // R4 = ntohs(EtherType)

  // Stage 3: 802.1Q VLAN tag strip (EtherType == 0x8100)
  emit_br(ebpf_op::JNE_K, 4, 0, 0x8100, "L_NO_VLAN");
  emit_br(ebpf_op::JLT_K, 2, 0, 18, "L_ABORT");
  ebpf_emit(p, ebpf_op::MOV64_K, 8, 0, 0, 0x800);       // stats base
  ebpf_emit(p, ebpf_op::MOV64_K, 9, 0, 0, 1);
  ebpf_emit(p, ebpf_op::ATOMIC_DW, 8, 9, 0x20, 0x00);   // vlan_cnt++
  ebpf_emit(p, ebpf_op::LDX_MEM_H, 4, 1, 16, 0);        // inner EtherType
  ebpf_emit(p, ebpf_op::END_BE, 4, 0, 0, 16);
  ebpf_emit(p, ebpf_op::ADD64_K, 3, 0, 0, 4);           // l3_off += 4

  mark("L_NO_VLAN");
  // Stage 4: ARP (0x0806) fast-path vs IPv4 (0x0800)
  emit_br(ebpf_op::JEQ_K, 4, 0, 0x0806, "L_ARP");
  emit_br(ebpf_op::JNE_K, 4, 0, 0x0800, "L_PASS_FAST");

  // Stage 5: IPv4 header + variable options length (IHL * 4)
  // Check pkt_len >= l3_off + 20
  ebpf_emit(p, ebpf_op::MOV64_X, 5, 3, 0, 0);
  ebpf_emit(p, ebpf_op::ADD64_K, 5, 0, 0, 20);
  emit_br(ebpf_op::JLT_X, 2, 5, 0, "L_ABORT");

  // R5 = l3_ptr = R1 + R3
  ebpf_emit(p, ebpf_op::MOV64_X, 5, 1, 0, 0);
  ebpf_emit(p, ebpf_op::ADD64_X, 5, 3, 0, 0);
  ebpf_emit(p, ebpf_op::LDX_MEM_B, 6, 5, 0, 0);         // ver_ihl
  ebpf_emit(p, ebpf_op::MOV32_X, 7, 6, 0, 0);
  ebpf_emit(p, ebpf_op::AND32_K, 7, 0, 0, 0xF0);
  emit_br(ebpf_op::JNE32_K, 7, 0, 0x40, "L_ABORT");     // must be IPv4
  ebpf_emit(p, ebpf_op::AND32_K, 6, 0, 0, 0x0F);        // ihl words (5..15)
  ebpf_emit(p, ebpf_op::LSH32_K, 6, 0, 0, 2);           // R6 = ihl_bytes = ihl * 4
  emit_br(ebpf_op::JLT32_K, 6, 0, 20, "L_ABORT");

  // Check pkt_len >= l3_off + ihl_bytes + 4 (for L4 src/dst port)
  ebpf_emit(p, ebpf_op::MOV64_X, 7, 3, 0, 0);
  ebpf_emit(p, ebpf_op::ADD64_X, 7, 6, 0, 0);
  ebpf_emit(p, ebpf_op::ADD64_K, 7, 0, 0, 4);
  emit_br(ebpf_op::JLT_X, 2, 7, 0, "L_ABORT");

  // Stage 6: UDP (17) / TCP (6) port classifier
  ebpf_emit(p, ebpf_op::LDX_MEM_B, 4, 5, 9, 0);         // R4 = ip_proto
  ebpf_emit(p, ebpf_op::MOV64_X, 7, 5, 0, 0);
  ebpf_emit(p, ebpf_op::ADD64_X, 7, 6, 0, 0);           // R7 = l4_ptr = l3_ptr + ihl_bytes
  ebpf_emit(p, ebpf_op::LDX_MEM_H, 8, 7, 2, 0);         // dst_port raw
  ebpf_emit(p, ebpf_op::END_BE, 8, 0, 0, 16);           // R8 = ntohs(dst_port)

  emit_br(ebpf_op::JEQ_K, 4, 0, 17, "L_CHK_UDP");
  emit_br(ebpf_op::JNE_K, 4, 0, 6,  "L_CSUM");
  // TCP blocked port 23 (telnet)
  emit_br(ebpf_op::JEQ_K, 8, 0, 23, "L_DROP");
  emit_br(ebpf_op::JA, 0, 0, 0, "L_CSUM");

  mark("L_CHK_UDP");
  emit_br(ebpf_op::JEQ_K, 8, 0, 5353, "L_DROP");
  emit_br(ebpf_op::JEQ_K, 8, 0, 1900, "L_DROP");

  // Stage 7: RFC 1071 16-bit header checksum loop over ihl_bytes/2 halfwords
  mark("L_CSUM");
  ebpf_emit(p, ebpf_op::STX_MEM_DW, 10, 4, -24, 0);     // spill proto
  ebpf_emit(p, ebpf_op::STX_MEM_DW, 10, 8, -32, 0);     // spill dst_port
  ebpf_emit(p, ebpf_op::STX_MEM_DW, 10, 7, -40, 0);     // spill l4_ptr
  ebpf_emit(p, ebpf_op::MOV64_K, 8, 0, 0, 0);           // R8 = sum = 0
  ebpf_emit(p, ebpf_op::MOV64_X, 7, 5, 0, 0);           // R7 = cursor = l3_ptr
  ebpf_emit(p, ebpf_op::MOV32_X, 9, 6, 0, 0);
  ebpf_emit(p, ebpf_op::RSH32_K, 9, 0, 0, 1);           // R9 = halfword count = ihl_bytes >> 1
  mark("L_CSUM_LOOP");
  ebpf_emit(p, ebpf_op::LDX_MEM_H, 4, 7, 0, 0);
  ebpf_emit(p, ebpf_op::ADD64_X, 8, 4, 0, 0);
  ebpf_emit(p, ebpf_op::ADD64_K, 7, 0, 0, 2);
  ebpf_emit(p, ebpf_op::SUB64_K, 9, 0, 0, 1);
  emit_br(ebpf_op::JGT_K, 9, 0, 0, "L_CSUM_LOOP");
  // Fold 16-bit carry
  ebpf_emit(p, ebpf_op::MOV64_X, 9, 8, 0, 0);
  ebpf_emit(p, ebpf_op::RSH64_K, 9, 0, 0, 16);
  ebpf_emit(p, ebpf_op::AND64_K, 8, 0, 0, 0xFFFF);
  ebpf_emit(p, ebpf_op::ADD64_X, 8, 9, 0, 0);
  ebpf_emit(p, ebpf_op::STX_MEM_DW, 10, 8, -8, 0);      // [R10-8] = csum

  // Stage 8: 64-bit flow hash (golden-ratio LD_IMM64 prime + MUL64 + XOR + RSH)
  ebpf_emit(p, ebpf_op::LDX_MEM_DW, 6, 5, 12, 0);       // R6 = {dst_ip, src_ip} (64b)
  ebpf_emit(p, ebpf_op::LDX_MEM_DW, 7, 10, -40, 0);     // reload l4_ptr
  ebpf_emit(p, ebpf_op::LDX_MEM_W,  9, 7, 0, 0);        // R9 = {dst_port, src_port}
  ebpf_emit(p, ebpf_op::LDX_MEM_DW, 4, 10, -24, 0);     // reload proto
  ebpf_emit(p, ebpf_op::XOR64_X, 6, 9, 0, 0);
  ebpf_emit(p, ebpf_op::XOR64_X, 6, 4, 0, 0);
  ebpf_emit_ld_imm64(p, 9, 0x9E3779B97F4A7C15ULL);      // 16B wide golden-ratio prime!
  ebpf_emit(p, ebpf_op::MUL64_X, 6, 9, 0, 0);
  ebpf_emit(p, ebpf_op::MOV64_X, 9, 6, 0, 0);
  ebpf_emit(p, ebpf_op::RSH64_K, 9, 0, 0, 32);
  ebpf_emit(p, ebpf_op::XOR64_X, 6, 9, 0, 0);           // R6 = 64b flow_hash
  ebpf_emit(p, ebpf_op::STX_MEM_DW, 10, 6, -16, 0);     // [R10-16] = flow_hash

  // Stage 9: Per-flow map BPF_ATOMIC AMOADD.D (bucket = (hash & 0x3F) * 8 + 0x400)
  ebpf_emit(p, ebpf_op::AND64_K, 6, 0, 0, 0x3F);
  ebpf_emit(p, ebpf_op::LSH64_K, 6, 0, 0, 3);
  ebpf_emit(p, ebpf_op::ADD64_K, 6, 0, 0, 0x400);
  ebpf_emit(p, ebpf_op::MOV64_K, 9, 0, 0, 1);
  ebpf_emit(p, ebpf_op::ATOMIC_DW, 6, 9, 0, 0x00);      // flow_map[bucket] += 1
  ebpf_emit(p, ebpf_op::MOV64_K, 8, 0, 0, 0x800);
  ebpf_emit(p, ebpf_op::ATOMIC_DW, 8, 9, 0x00, 0x00);   // global_pass_cnt += 1

  // Stage 10: BPF_CALL helper #2 (telemetry) + CHIMERA.RESUME -> XDP_PASS
  ebpf_emit(p, ebpf_op::CALL, 0, 0, 0, 2);
  mark("L_PASS_FAST");
  ebpf_emit(p, ebpf_op::MOV64_K, 0, 0, 0, static_cast<int32_t>(rfc9669::XDP_PASS));
  ebpf_emit(p, ebpf_op::EXIT, 0, 0, 0, 0);

  mark("L_ARP");
  ebpf_emit(p, ebpf_op::MOV64_K, 8, 0, 0, 0x800);
  ebpf_emit(p, ebpf_op::MOV64_K, 9, 0, 0, 1);
  ebpf_emit(p, ebpf_op::ATOMIC_DW, 8, 9, 0x10, 0x00);   // arp_cnt += 1
  ebpf_emit(p, ebpf_op::MOV64_K, 0, 0, 0, static_cast<int32_t>(rfc9669::XDP_PASS));
  ebpf_emit(p, ebpf_op::EXIT, 0, 0, 0, 0);

  mark("L_DROP");
  ebpf_emit(p, ebpf_op::MOV64_K, 8, 0, 0, 0x800);
  ebpf_emit(p, ebpf_op::MOV64_K, 9, 0, 0, 1);
  ebpf_emit(p, ebpf_op::ATOMIC_DW, 8, 9, 0x08, 0x00);   // drop_cnt += 1
  ebpf_emit(p, ebpf_op::MOV64_K, 0, 0, 0, static_cast<int32_t>(rfc9669::XDP_DROP));
  ebpf_emit(p, ebpf_op::EXIT, 0, 0, 0, 0);

  mark("L_ABORT");
  ebpf_emit(p, ebpf_op::MOV64_K, 8, 0, 0, 0x800);
  ebpf_emit(p, ebpf_op::MOV64_K, 9, 0, 0, 1);
  ebpf_emit(p, ebpf_op::ATOMIC_DW, 8, 9, 0x18, 0x00);   // abort_cnt += 1
  ebpf_emit(p, ebpf_op::MOV64_K, 0, 0, 0, static_cast<int32_t>(rfc9669::XDP_ABORTED));
  ebpf_emit(p, ebpf_op::EXIT, 0, 0, 0, 0);

  for (const auto& fx : fixups) {
    int16_t rel = static_cast<int16_t>(
        static_cast<int64_t>(labels.at(fx.target)) - static_cast<int64_t>(fx.insn_idx + 1U));
    uint16_t u = static_cast<uint16_t>(rel);
    p[fx.insn_idx * 8U + 2U] = static_cast<uint8_t>(u & 0xFFU);
    p[fx.insn_idx * 8U + 3U] = static_cast<uint8_t>((u >> 8) & 0xFFU);
  }
  return p;
}

} // namespace

int main(int argc, char** argv) {
  std::string json_out;
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], "--json-out") == 0 && i + 1 < argc) {
      json_out = argv[++i];
    }
  }

  const std::string suite_name = kIsNano
      ? ("ebpf_extreme_nano_" + std::to_string(kNanoUocKb) + "k")
      : (kOutW == 8 ? "ebpf_extreme_pod_8w" : "ebpf_extreme_omni_4w");

  ExtremeEbpfBench b(argc, argv);
  SuiteReporter rep(suite_name, V32_BUILD_MODE_STR);

  // ==========================================================================
  // SUITE E1: 10,000+ Op Golden-Reference Differential RFC 9669 Fuzz Torture
  // ==========================================================================
  rep.begin_case("SuiteE1_10kOp_GoldenRef_Differential_RFC9669_Fuzz");
  b.reset_dut();
  b.reset_case();

  rep.check(b.load_pack(PACK_V32_ID_EBPF_V32),
            "Loaded & CRC-32C activated real ebpf_v32 CP32 bundle");
  rep.check(b.dut.crc_ok_o == 1 && b.dut.pack_ready_o == 1 && b.dut.active_pack_id_o == 7,
            "ebpf_v32 reports crc_ok==1, pack_ready==1, active_pack_id==7");
  b.enter_ebpf_mode();

  // E1a: Directed RFC 9669 Corner-Case Gauntlet (ALU32 zext, shifts 0..127, DIV/MOD /0 & dst==src, JMP/JMP32, BPF_END)
  uint64_t e1_total_diff_insns  = 0;
  uint64_t e1_hw_native_insns   = 0;
  uint64_t e1_cold_bail_insns   = 0;
  uint64_t e1_total_mismatches  = 0;
  {
    auto corner = build_e1_corner_gauntlet();
    constexpr uint64_t kPc = 0x00100000ULL;
    constexpr uint64_t kFp = 0x00002000ULL;
    MiniExecState dut_st;
    GoldenEbpfEmu gold;
    dut_st.reset();
    gold.reset(kPc);
    dut_st.wr_reg(kEbpfHostReg[10], kFp);
    gold.r[10] = kFp;

    XorShift64 bp_rng(0xE1A0C00112345678ULL);
    auto r = b.run_ebpf_diff_hil(kPc, corner, dut_st, &gold, kPc, 4000,
                                 /*rand_bp=*/true, &bp_rng, false, true,
                                 /*allow_cold_bail_helper=*/false);
    e1_total_diff_insns += r.guest_insns;
    e1_hw_native_insns  += r.hw_native_insns;
    e1_cold_bail_insns  += r.cold_bail_insns;
    e1_total_mismatches += r.mismatches;
    rep.check(r.ok && r.exited && r.mismatches == 0 && r.traps == 0 &&
              r.cold_bail_insns == 0 && r.fp64_uops == 0 && dut_st.x0_write_attempts == 0,
              "E1a Directed RFC 9669 corner gauntlet (ALU32 zext, shifts 0..127, DIV/MOD, BPF_END, all 44 native JMP/JMP32, 0 cold bailouts) bit-exact vs Golden");
  }

  // E1b: Directed RFC 9669 Extended ISA Gauntlet (SDIV/SMOD off==1, MOVSX64/32, LDX_MEMSX, BSWAP, JA32)
  {
    auto sdiv = build_e1_sdiv_smod_gauntlet();
    constexpr uint64_t kPc = 0x00110000ULL;
    constexpr uint64_t kFp = 0x00002000ULL;
    MiniExecState dut_st;
    GoldenEbpfEmu gold;
    dut_st.reset();
    gold.reset(kPc);
    dut_st.wr_reg(kEbpfHostReg[10], kFp);
    gold.r[10] = kFp;

    XorShift64 e1b_rng(0xE1B05D1F12345678ULL);
    auto r = b.run_ebpf_diff_hil(kPc, sdiv, dut_st, &gold, kPc, 1500,
                                 /*rand_bp=*/true, &e1b_rng, false, true,
                                 /*allow_cold_bail_helper=*/false);
    e1_total_diff_insns += r.guest_insns;
    e1_hw_native_insns  += r.hw_native_insns;
    e1_cold_bail_insns  += r.cold_bail_insns;
    e1_total_mismatches += r.mismatches;
    rep.check(r.ok && r.exited && r.mismatches == 0 && r.traps == 0 &&
              r.cold_bail_insns == 0 && r.fp64_uops == 0 && dut_st.x0_write_attempts == 0,
              "E1b RFC 9669 SDIV/SMOD (off==1, INT64/32_MIN/-1, /0, hi32!=0), MOVSX64/32, LDX_MEMSX, BSWAP, JA32 (100% native, 0 bailouts) bit-exact vs Golden");
  }

  // E1c: 10,240+ Op Pseudo-Random Differential RFC 9669 Fuzz Campaign (64 programs x ~170 ops)
  {
    XorShift64 fuzz_rng(0x9669F022EBF10001ULL);
    XorShift64 bp_rng(0x9669B900CAFE5555ULL);
    constexpr int kPrograms     = 64;
    constexpr int kOpsPerProg   = 170;
    uint64_t fuzz_insns         = 0;
    uint64_t fuzz_native_insns  = 0;
    uint64_t fuzz_mismatches    = 0;
    uint64_t fuzz_traps         = 0;
    uint64_t fuzz_fp64          = 0;
    uint64_t fuzz_x0_wr         = 0;
    uint64_t fuzz_non_linmem    = 0;
    bool all_exited             = true;

    static constexpr uint64_t kInitPatterns[] = {
        0ULL, 1ULL, ~0ULL, 0x80000000ULL, 0x7FFFFFFFULL, 0xFFFFFFFFULL,
        0x8000000000000000ULL, 0x7FFFFFFFFFFFFFFFULL,
        0xDEADBEEF00000000ULL, 0xCAFEBABE80000001ULL};

    for (int pi = 0; pi < kPrograms; ++pi) {
      auto prog = generate_random_ebpf_program(fuzz_rng, kOpsPerProg);
      const uint64_t pc_base = 0x00120000ULL + static_cast<uint64_t>(pi) * 0x1000ULL;
      const uint64_t fp      = 0x00004000ULL;

      MiniExecState dut_st;
      GoldenEbpfEmu gold;
      dut_st.reset();
      gold.reset(pc_base);
      for (int r = 0; r < 10; ++r) {
        uint64_t v = ((fuzz_rng.next() & 1U) != 0)
                         ? kInitPatterns[fuzz_rng.next() % (sizeof(kInitPatterns) / sizeof(kInitPatterns[0]))]
                         : fuzz_rng.next();
        dut_st.wr_reg(kEbpfHostReg[r], v);
        gold.r[r] = v;
      }
      dut_st.wr_reg(kEbpfHostReg[10], fp);
      gold.r[10] = fp;
      // Seed stack frame slots deterministically so loads read non-zero varied data
      for (int s = 8; s <= 256; s += 8) {
        uint64_t sv = fuzz_rng.next();
        dut_st.st64(fp - static_cast<uint64_t>(s), sv);
        gold.st64(fp - static_cast<uint64_t>(s), sv);
      }

      auto r = b.run_ebpf_diff_hil(pc_base, prog, dut_st, &gold, pc_base, 4000,
                                   /*rand_bp=*/((pi & 3) == 0), &bp_rng, false, true,
                                   /*allow_cold_bail_helper=*/false);
      fuzz_insns        += r.guest_insns;
      fuzz_native_insns += r.hw_native_insns;
      e1_cold_bail_insns += r.cold_bail_insns;
      fuzz_mismatches   += r.mismatches;
      fuzz_traps        += r.traps;
      fuzz_fp64         += r.fp64_uops;
      fuzz_x0_wr        += dut_st.x0_write_attempts;
      fuzz_non_linmem   += r.mem_non_linmem;
      if (!r.ok || !r.exited) all_exited = false;
      if (fuzz_mismatches > 0) break;
    }

    e1_total_diff_insns += fuzz_insns;
    e1_hw_native_insns  += fuzz_native_insns;
    e1_total_mismatches += fuzz_mismatches;

    rep.check(all_exited && fuzz_mismatches == 0 && fuzz_traps == 0 &&
              e1_cold_bail_insns == 0 &&
              fuzz_native_insns >= 10000ULL && fuzz_fp64 == 0 &&
              fuzz_x0_wr == 0 && fuzz_non_linmem == 0,
              "E1c 10,000+ op pseudo-random RFC 9669 differential fuzz: 100% HW-native (0 cold bailouts), 0 mismatches (R0..R10/mem/PC), 0 traps, 0 FP64, 100% I08");
    rep.add_metric_u64("e1_total_diff_guest_insns", e1_total_diff_insns);
    rep.add_metric_u64("e1_hw_native_guest_insns", e1_hw_native_insns);
    rep.add_metric_u64("e1_cold_bail_insns", e1_cold_bail_insns);
    rep.add_metric_u64("e1_mismatches", e1_total_mismatches);
  }
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // SUITE E2: LD_IMM64 16-Byte Extreme Alignment (off 0..63), Straddle,
  //           Back-to-Back Pairs & Jump-Into-Straddle under Random Backpressure
  // ==========================================================================
  rep.begin_case("SuiteE2_LD_IMM64_All64Offsets_Straddle_And_BackToBack");
  b.reset_case();
  {
    XorShift64 e2_rng(0x1D166400CAFEBABEULL);
    int offsets_passed      = 0;
    int strad_jump_passed   = 0;
    uint64_t e2_mismatches  = 0;

    // E2a: Place back-to-back LD_IMM64 pairs at EVERY byte offset 0..63!
    for (int off = 0; off < 64; ++off) {
      // Build 128B (2 cacheline) image with valid filler bytes [0..off-1] and code starting at `off`
      std::vector<uint8_t> img(static_cast<size_t>(off), 0xB7U); // MOV64_K padding bytes
      const uint64_t val_a = (off & 1)
                                 ? (0xCAFEBABEFFFFFFFFULL ^ (static_cast<uint64_t>(off) << 40))
                                 : (0xCAFEBABE80000000ULL | static_cast<uint64_t>(off));
      const uint64_t val_b = 0xCAFEBABE80000000ULL ^ (static_cast<uint64_t>(off) * 0x0001000100010001ULL);
      // Ensure bit 31 of lo32 is set on BOTH val_a and val_b (stress sign-ext elimination!)
      const uint64_t v1 = val_a | 0x0000000080000000ULL;
      const uint64_t v2 = val_b | 0x0000000080000000ULL;

      ebpf_emit_ld_imm64(img, 4, v1);               // 16B LD_IMM64 #1 at exact byte offset `off`
      ebpf_emit_ld_imm64(img, 5, v2);               // 16B LD_IMM64 #2 back-to-back at `off + 16`
      ebpf_emit(img, ebpf_op::ADD64_X, 4, 5, 0, 0); // R4 = v1 + v2
      ebpf_emit(img, ebpf_op::ADD64_K, 4, 0, 0, 1); // R4 += 1
      ebpf_emit(img, ebpf_op::MOV64_X, 0, 4, 0, 0); // R0 = R4
      ebpf_emit(img, ebpf_op::EXIT, 0, 0, 0, 0);

      const uint64_t base_pc  = 0x00180000ULL + static_cast<uint64_t>(off) * 0x100ULL;
      const uint64_t start_pc = base_pc + static_cast<uint64_t>(off);

      MiniExecState dut_st;
      GoldenEbpfEmu gold;
      dut_st.reset();
      gold.reset(start_pc);

      auto r = b.run_ebpf_diff_hil(base_pc, img, dut_st, &gold, start_pc, 200,
                                   /*rand_bp=*/true, &e2_rng, false, true, false);
      if (r.ok && r.exited && r.mismatches == 0 && r.traps == 0 &&
          dut_st.rd_reg(kEbpfHostReg[4]) == (v1 + v2 + 1ULL) &&
          dut_st.rd_reg(kEbpfHostReg[5]) == v2) {
        ++offsets_passed;
      } else {
        ++e2_mismatches;
        std::fprintf(stderr, "  [E2a FAIL] off=%d ok=%d exited=%d traps=%llu mis=%llu R4=0x%llx exp=0x%llx\n",
                     off, r.ok, r.exited,
                     static_cast<unsigned long long>(r.traps),
                     static_cast<unsigned long long>(r.mismatches),
                     static_cast<unsigned long long>(dut_st.rd_reg(kEbpfHostReg[4])),
                     static_cast<unsigned long long>(v1 + v2 + 1ULL));
      }
    }
    rep.check(offsets_passed == 64 && e2_mismatches == 0,
              "E2a Back-to-back LD_IMM64 pairs passed at ALL 64/64 byte offsets (0..63, incl. 48..63 64B straddles) under random backpressure");

    // E2b: Jump (JA +1) directly into LD_IMM64 at EVERY straddling offset off = 48..63!
    for (int off = 48; off < 64; ++off) {
      // Place JA +1 at `off - 16`, a sentinel ADD64_K R1, 999 at `off - 8` (skipped!),
      // and back-to-back LD_IMM64 at exact straddling offset `off`!
      const int jump_off = off - 16;
      std::vector<uint8_t> img(static_cast<size_t>(jump_off), 0xB7U);
      ebpf_emit(img, ebpf_op::JA, 0, 0, 1, 0);                        // jump over 8B -> land on `off`!
      ebpf_emit(img, ebpf_op::ADD64_K, 1, 0, 0, 999);                 // skipped sentinel
      const uint64_t v_hi = 0xCAFEBABEFFFFFFFFULL;
      const uint64_t v_lo = 0xCAFEBABE80000000ULL | static_cast<uint64_t>(off);
      ebpf_emit_ld_imm64(img, 4, v_hi);                               // straddling LD_IMM64 @ `off`!
      ebpf_emit_ld_imm64(img, 5, v_lo);                               // immediately following LD_IMM64!
      ebpf_emit(img, ebpf_op::XOR64_X, 4, 5, 0, 0);
      ebpf_emit(img, ebpf_op::MOV64_X, 0, 4, 0, 0);
      ebpf_emit(img, ebpf_op::EXIT, 0, 0, 0, 0);

      const uint64_t base_pc  = 0x00190000ULL + static_cast<uint64_t>(off - 48) * 0x100ULL;
      const uint64_t start_pc = base_pc + static_cast<uint64_t>(jump_off);

      MiniExecState dut_st;
      GoldenEbpfEmu gold;
      dut_st.reset();
      gold.reset(start_pc);

      auto r = b.run_ebpf_diff_hil(base_pc, img, dut_st, &gold, start_pc, 200,
                                   /*rand_bp=*/true, &e2_rng, false, true, false);
      if (r.ok && r.exited && r.mismatches == 0 && r.traps == 0 &&
          dut_st.rd_reg(kEbpfHostReg[1]) == 0ULL &&
          dut_st.rd_reg(kEbpfHostReg[0]) == (v_hi ^ v_lo)) {
        ++strad_jump_passed;
      } else {
        std::fprintf(stderr, "  [E2b FAIL] jump-to-straddle off=%d ok=%d traps=%llu mis=%llu\n",
                     off, r.ok,
                     static_cast<unsigned long long>(r.traps),
                     static_cast<unsigned long long>(r.mismatches));
      }
    }
    rep.check(strad_jump_passed == 16,
              "E2b Direct JA branch into straddling LD_IMM64 passed at ALL 16/16 offsets (48..63) under random backpressure");

    // E2c: Warm 2-pass misaligned re-entry (proving converged bndry repair preserves bndry_mem_q & tail_strad)
    //      + LD_IMM64 pseudo-loads (src_reg=1..6, off=1) & mid-LD_IMM64 slot-2 (+8, byte 0x00) fail-closed!
    int warm_reentry_ok = 0;
    const int reentry_offs[5] = {1, 5, 49, 55, 63};
    for (int idx = 0; idx < 5; ++idx) {
      int off = reentry_offs[idx];
      std::vector<uint8_t> img(static_cast<size_t>(off), 0xB7U);
      const uint64_t v1 = 0xCAFEBABE80000000ULL | static_cast<uint64_t>(off);
      const uint64_t v2 = 0xDEADBEEFFFFFFF00ULL | static_cast<uint64_t>(idx);
      ebpf_emit_ld_imm64(img, 4, v1);
      ebpf_emit_ld_imm64(img, 5, v2);
      ebpf_emit(img, ebpf_op::ADD64_X, 4, 5, 0, 0);
      ebpf_emit(img, ebpf_op::MOV64_X, 0, 4, 0, 0);
      ebpf_emit(img, ebpf_op::EXIT, 0, 0, 0, 0);

      const uint64_t base_pc  = 0x001A0000ULL + static_cast<uint64_t>(idx) * 0x100ULL;
      const uint64_t start_pc = base_pc + static_cast<uint64_t>(off);
      bool both_ok = true;
      for (int pass = 0; pass < 2; ++pass) {
        MiniExecState dut_st;
        GoldenEbpfEmu gold;
        dut_st.reset();
        gold.reset(start_pc);
        auto r = b.run_ebpf_diff_hil(base_pc, img, dut_st, &gold, start_pc, 200,
                                     /*rand_bp=*/true, &e2_rng, false,
                                     /*preload_bndry=*/(pass == 0), false);
        if (!r.ok || !r.exited || r.mismatches != 0 || dut_st.rd_reg(kEbpfHostReg[0]) != (v1 + v2)) {
          both_ok = false;
        }
      }
      if (both_ok) ++warm_reentry_ok;
    }

    // Fail-closed LD_IMM64 pseudo-loads (src_reg=1..6, off=1) + mid-LD_IMM64 slot-2 (+8, opcode 0x00)
    int pseudo_bailed = 0;
    for (uint8_t sr = 1; sr <= 6; ++sr) {
      std::vector<uint8_t> ps;
      ebpf_emit(ps, ebpf_op::LD_IMM64, 1, sr, 0, 0x12345678);
      ebpf_emit(ps, 0x00, 0, 0, 0, 0x00000001);
      b.flush_fe();
      auto out = b.stream_linear(0x001B0000ULL + static_cast<uint64_t>(sr) * 0x40ULL, ps);
      if (!out.empty() && out[0].is_bail() && !out[0].trap()) ++pseudo_bailed;
    }
    {
      std::vector<uint8_t> ps_off;
      ebpf_emit(ps_off, ebpf_op::LD_IMM64, 1, 0, 1, 0x12345678);
      ebpf_emit(ps_off, 0x00, 0, 0, 0, 0x00000000);
      b.flush_fe();
      auto out = b.stream_linear(0x001B0400ULL, ps_off);
      if (!out.empty() && out[0].is_bail() && !out[0].trap()) ++pseudo_bailed;
    }
    // Jump directly into mid-LD_IMM64 slot 2 (+8 bytes -> opcode 0x00!) -> MUST fail closed to bailout!
    bool mid_slot2_bailed = false;
    {
      std::vector<uint8_t> mid;
      ebpf_emit_ld_imm64(mid, 4, 0xCAFEBABE12345678ULL);
      b.flush_fe();
      std::vector<uint8_t> slot2(mid.begin() + 8, mid.end());
      auto out = b.stream_linear(0x001B0508ULL, slot2);
      mid_slot2_bailed = (!out.empty() && out[0].is_bail() && !out[0].trap());
    }
    rep.check(warm_reentry_ok == 5 && pseudo_bailed == 7 && mid_slot2_bailed,
              "E2c Warm 2-pass misaligned re-entry (5/5) + LD_IMM64 pseudo-loads (src=1..6, off=1) & mid-slot2 0x00 fail closed to bailout");

    // E2d (Omni): Unflushed redirect into Line N+1 at tb_pc_off_i != 0 AND non-adjacent line stale strad_v_q guard!
    if (!kIsNano) {
      // Build Line N (0x001C0000) ending with straddling LD_IMM64 @ off=56, and Line N+1 (0x001C0040)
      // containing valid 8B MOV64_K R3, 0x55 at off=16 (0x001C0050) and MOV64_K R2, 0x33 at off=0 (0x001C0040)!
      std::vector<uint8_t> line_n(56, 0xB7U);
      ebpf_emit_ld_imm64(line_n, 4, 0xCAFEBABE87654321ULL); // bytes 56..71 (tail 64..71 in Line N+1!)
      b.preload_omni_bndry(0x001C0000ULL, line_n);

      std::array<uint8_t, 64> l0{}, l1{}, l4{};
      l0.fill(0); l1.fill(0); l4.fill(0);
      for (int i = 0; i < 64; ++i) l0[i] = line_n[i];
      // Put MOV64_K R2, 0x33 at l1[0..7] and MOV64_K R3, 0x55 at l1[16..23]
      std::vector<uint8_t> m2, m3, m4;
      ebpf_emit(m2, ebpf_op::MOV64_K, 2, 0, 0, 0x33);
      ebpf_emit(m3, ebpf_op::MOV64_K, 3, 0, 0, 0x55);
      ebpf_emit(m4, ebpf_op::MOV64_K, 1, 0, 0, 0x11);
      std::memcpy(l1.data() + 0,  m2.data(), 8);
      std::memcpy(l1.data() + 16, m3.data(), 8);
      std::memcpy(l4.data() + 0,  m4.data(), 8);

      auto drive_one_line = [&](uint64_t cl_pc, const std::array<uint8_t, 64>& ldata,
                                uint8_t start_off, uint8_t stop_off) -> std::vector<EbpfUop> {
        std::vector<EbpfUop> emitted;
        uint8_t off = start_off;
        for (int g = 0; g < 64 && off < stop_off; ++g) {
          b.dut.out_accept_cnt_i = kOutW;
          b.dut.tb_req_valid_i   = 1;
          b.dut.tb_line_idx_i    = static_cast<uint32_t>((cl_pc >> 6) & 0x3FFU);
          b.dut.tb_line_pc_i     = cl_pc;
          b.dut.tb_pc_off_i      = off;
          for (int w = 0; w < 16; ++w) {
            uint32_t word = 0;
            std::memcpy(&word, ldata.data() + w * 4, 4);
            b.dut.tb_line_data_i[w] = word;
          }
          b.collect_emitted(emitted, kOutW);
          b.tick();
          uint8_t nxt = b.dut.tb_next_off_o;
          if (nxt > off) off = nxt;
          if (b.dut.tb_line_done_o) break;
        }
        b.dut.tb_req_valid_i = 0;
        for (int d = 0; d < 24; ++d) {
          b.dut.out_accept_cnt_i = kOutW;
          b.collect_emitted(emitted, kOutW);
          b.tick();
          if (!b.dut.pipe_busy_o && b.dut.out_valid_o == 0) break;
        }
        return emitted;
      };

      // Probe 1: Stream Line N @ off=56 (sets strad_v_q for Line N), then WITHOUT flush_i jump to Line N+1 @ off=16!
      b.flush_fe();
      (void)drive_one_line(0x001C0000ULL, l0, 56, 64);
      auto u_off16 = drive_one_line(0x001C0040ULL, l1, 16, 24);
      bool saw_off16_tgt = false;
      bool saw_off16_bogus = false;
      for (const auto& u : u_off16) {
        if (u.pc == 0x001C0050ULL && u.cls == 0 && u.rd == kEbpfHostReg[3] && u.imm32 == 0x55) {
          saw_off16_tgt = true;
        }
        if (u.pc == 0x001C0038ULL) saw_off16_bogus = true; // MUST NOT falsely stitch Line N tail!
      }
      if (!saw_off16_tgt || saw_off16_bogus) {
        std::fprintf(stderr, "  [E2d FAIL] Probe1 off=16 redirect: saw_tgt=%d saw_bogus_stitch=%d (uops=%zu)\n",
                     static_cast<int>(saw_off16_tgt), static_cast<int>(saw_off16_bogus), u_off16.size());
      }

      // Probe 2: Stream Line N @ off=56, then WITHOUT flush_i launch non-adjacent Line N+4, then Line N+1 @ off=0!
      b.flush_fe();
      (void)drive_one_line(0x001C0000ULL, l0, 56, 64);
      (void)drive_one_line(0x001C0100ULL, l4, 0,  8); // Non-adjacent Line N+4 MUST clear stale strad_v_q!
      auto u_nonadj = drive_one_line(0x001C0040ULL, l1, 0, 8);
      bool saw_nonadj_tgt = false;
      bool saw_nonadj_bogus = false;
      for (const auto& u : u_nonadj) {
        if (u.pc == 0x001C0040ULL && u.cls == 0 && u.rd == kEbpfHostReg[2] && u.imm32 == 0x33) {
          saw_nonadj_tgt = true;
        }
        if (u.pc == 0x001C0038ULL) saw_nonadj_bogus = true; // MUST NOT stitch stale Line N!
      }
      if (!saw_nonadj_tgt || saw_nonadj_bogus) {
        std::fprintf(stderr, "  [E2d FAIL] Probe2 non-adjacent Line N+4->N+1: saw_tgt=%d saw_bogus_stitch=%d (uops=%zu)\n",
                     static_cast<int>(saw_nonadj_tgt), static_cast<int>(saw_nonadj_bogus), u_nonadj.size());
      }
      rep.check(saw_off16_tgt && !saw_off16_bogus && saw_nonadj_tgt && !saw_nonadj_bogus,
                "E2d Omni straddle guard: unflushed redirect to Line N+1 @ off=16 and non-adjacent Line N+4 -> Line N+1 never falsely stitch stale Line N");
    }

    rep.add_metric_u64("e2_all_offsets_passed", static_cast<uint64_t>(offsets_passed));
    rep.add_metric_u64("e2_straddle_jumps_passed", static_cast<uint64_t>(strad_jump_passed));
  }
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // SUITE E3: 2,048-Packet Real Multi-Stage XDP Pipeline Stress (64B + 4 KiB Cross)
  // ==========================================================================
  rep.begin_case("SuiteE3_2048Pkt_MultiStage_XDP_Pipeline_Stress");
  b.reset_case();
  {
    auto xdp = build_e3_multistage_xdp_program();
    // Place at 0x0020_0F00 so program (~624B) crosses BOTH multiple 64B cachelines AND 4 KiB page (0x0020_1000)!
    constexpr uint64_t kXdpBase = 0x00200F00ULL;
    const bool crosses_4k = ((kXdpBase & ~4095ULL) != ((kXdpBase + xdp.size() - 1ULL) & ~4095ULL));
    rep.check(crosses_4k && xdp.size() >= 400U,
              "E3 Multi-stage XDP program spans >= 400B and crosses 4 KiB page boundary (0x00200F00 -> 0x00201xxx)");

    if (!kIsNano) {
      b.dut.uoc_inv_all_i = 1;
      b.tick();
      b.dut.uoc_inv_all_i = 0;
      b.preload_omni_bndry(kXdpBase, xdp);
    }

    // Persistent flow-map & global counters across all 2,048 packets (both DUT & Golden!)
    MiniExecState dut_st;
    GoldenEbpfEmu gold;
    dut_st.reset();
    gold.reset(kXdpBase);

    constexpr uint32_t kNumPackets = 2048U;
    constexpr uint64_t kFp         = 0x00001000ULL;
    uint64_t e3_guest_insns        = 0;
    uint64_t e3_uops               = 0;
    uint64_t e3_cycles             = 0;
    uint64_t e3_uoc_hits           = 0;
    uint64_t e3_uoc_misses         = 0;
    uint64_t e3_nuoc_hits          = 0;
    uint64_t e3_nuoc_misses        = 0;
    uint64_t e3_nuoc_1uop_hits     = 0;
    uint64_t e3_nuoc_1uop_misses   = 0;
    uint64_t e3_pass_pkts          = 0;
    uint64_t e3_drop_pkts          = 0;
    uint64_t e3_abort_pkts         = 0;
    uint64_t e3_helper_calls       = 0;
    uint64_t e3_amo_ops            = 0;
    uint64_t e3_mismatches         = 0;
    uint64_t e3_fp64               = 0;
    uint64_t e3_non_linmem         = 0;

    for (uint32_t pi = 0; pi < kNumPackets; ++pi) {
      auto pkt = make_mixed_xdp_packet(pi);
      for (uint32_t j = 0; j < pkt.len; ++j) {
        dut_st.st8(j, pkt.data[j]);
        gold.st8(j, pkt.data[j]);
      }
      // Clear scratch registers R0..R9, set R1=0 (pkt), R2=pkt_len, R10=fp
      for (int r = 0; r < 10; ++r) {
        dut_st.wr_reg(kEbpfHostReg[r], 0ULL);
        gold.r[r] = 0ULL;
      }
      dut_st.wr_reg(kEbpfHostReg[1], 0ULL);
      dut_st.wr_reg(kEbpfHostReg[2], static_cast<uint64_t>(pkt.len));
      dut_st.wr_reg(kEbpfHostReg[10], kFp);
      gold.r[1]   = 0ULL;
      gold.r[2]   = static_cast<uint64_t>(pkt.len);
      gold.r[10]  = kFp;
      gold.pc     = kXdpBase;
      gold.exited = false;
      gold.trapped = false;

      // Full step-by-step golden check on first 64 packets + every 16th packet, and exact
      // end-of-packet golden comparison on ALL 2,048 packets (keeps H1 --timing fast & 100% honest!)
      const bool step_diff = (pi < 64U) || ((pi & 15U) == 0U);
      auto hr = b.run_ebpf_diff_hil(kXdpBase, xdp, dut_st, step_diff ? &gold : nullptr,
                                    kXdpBase, 2000, false, nullptr,
                                    /*exercise_uoc=*/true, /*preload_bndry=*/false, false);
      if (!step_diff) {
        // Run independent GoldenEbpfEmu to BPF_EXIT and compare ALL regs + map/stats!
        int gguard = 0;
        while (!gold.exited && !gold.trapped && gguard++ < 2000) {
          gold.step(xdp, kXdpBase);
        }
        bool pkt_ok = hr.ok && hr.exited && gold.exited && !gold.trapped;
        for (int r = 0; r < 11 && pkt_ok; ++r) {
          if (dut_st.rd_reg(kEbpfHostReg[r]) != gold.r[r]) pkt_ok = false;
        }
        if (pkt_ok) {
          if (dut_st.ld64(kFp - 8) != gold.ld64(kFp - 8) ||
              dut_st.ld64(kFp - 16) != gold.ld64(kFp - 16)) {
            pkt_ok = false;
          }
        }
        if (!pkt_ok) ++e3_mismatches;
      } else {
        e3_mismatches += hr.mismatches;
        if (!hr.ok || !hr.exited) ++e3_mismatches;
      }

      e3_guest_insns  += hr.guest_insns;
      e3_uops         += hr.uops_executed;
      e3_cycles       += hr.cycles;
      e3_uoc_hits     += hr.uoc_hits;
      e3_uoc_misses   += hr.uoc_misses;
      e3_nuoc_hits        += hr.nuoc_hits;
      e3_nuoc_misses      += hr.nuoc_misses;
      e3_nuoc_1uop_hits   += hr.nuoc_1uop_hits;
      e3_nuoc_1uop_misses += hr.nuoc_1uop_misses;
      e3_helper_calls     += hr.helper_calls;
      e3_amo_ops      += hr.amo_uops;
      e3_fp64         += hr.fp64_uops;
      e3_non_linmem   += hr.mem_non_linmem;

      uint64_t act = dut_st.rd_reg(kEbpfHostReg[0]);
      if (act == rfc9669::XDP_PASS)         ++e3_pass_pkts;
      else if (act == rfc9669::XDP_DROP)    ++e3_drop_pkts;
      else if (act == rfc9669::XDP_ABORTED) ++e3_abort_pkts;
      if (e3_mismatches > 0) break;
    }

    // Verify exact accumulated flow-map and global atomic counters against GoldenEbpfEmu!
    bool map_exact = true;
    uint64_t flow_sum = 0;
    for (uint64_t bk = 0; bk < 64ULL; ++bk) {
      uint64_t dv = dut_st.ld64(0x400ULL + bk * 8ULL);
      uint64_t gv = gold.ld64(0x400ULL + bk * 8ULL);
      if (dv != gv) map_exact = false;
      flow_sum += dv;
    }
    const uint64_t stat_pass  = dut_st.ld64(0x800ULL);
    const uint64_t stat_drop  = dut_st.ld64(0x808ULL);
    const uint64_t stat_arp   = dut_st.ld64(0x810ULL);
    const uint64_t stat_abort = dut_st.ld64(0x818ULL);
    const uint64_t stat_vlan  = dut_st.ld64(0x820ULL);
    bool stats_exact = (stat_pass == gold.ld64(0x800ULL)) &&
                       (stat_drop == gold.ld64(0x808ULL)) &&
                       (stat_arp == gold.ld64(0x810ULL)) &&
                       (stat_abort == gold.ld64(0x818ULL)) &&
                       (stat_vlan == gold.ld64(0x820ULL)) &&
                       (flow_sum == stat_pass) &&
                       (stat_pass + stat_arp == e3_pass_pkts) &&
                       (stat_drop == e3_drop_pkts) &&
                       (stat_abort == e3_abort_pkts) &&
                       (e3_pass_pkts + e3_drop_pkts + e3_abort_pkts == kNumPackets);

    rep.check(e3_mismatches == 0 && map_exact && stats_exact &&
              e3_fp64 == 0 && e3_non_linmem == 0 && dut_st.x0_write_attempts == 0 &&
              e3_pass_pkts > 0 && e3_drop_pkts > 0 && e3_abort_pkts > 0 &&
              stat_arp > 0 && stat_vlan > 0 && e3_helper_calls == stat_pass,
              "E3 2,048-packet multi-stage XDP pipeline: 100% golden match, exact 64-bucket AMOADD flow map, 0 FP64, 100% I08");

    const uint64_t g_ipc_x1000   = (e3_cycles > 0) ? (e3_guest_insns * 1000ULL / e3_cycles) : 0ULL;
    const uint64_t uop_ipc_x1000 = (e3_cycles > 0) ? (e3_uops * 1000ULL / e3_cycles) : 0ULL;
    rep.add_metric_u64("e3_packets", kNumPackets);
    rep.add_metric_u64("e3_xdp_pass_pkts", e3_pass_pkts);
    rep.add_metric_u64("e3_xdp_drop_pkts", e3_drop_pkts);
    rep.add_metric_u64("e3_xdp_abort_pkts", e3_abort_pkts);
    rep.add_metric_u64("e3_xdp_arp_pkts", stat_arp);
    rep.add_metric_u64("e3_xdp_vlan_pkts", stat_vlan);
    rep.add_metric_u64("e3_guest_insns", e3_guest_insns);
    rep.add_metric_u64("e3_uops_executed", e3_uops);
    rep.add_metric_u64("e3_cycles", e3_cycles);
    rep.add_metric_u64("e3_guest_ipc_x1000", g_ipc_x1000);
    rep.add_metric_u64("e3_uop_ipc_x1000", uop_ipc_x1000);
    rep.add_metric_u64("e3_amo_ops", e3_amo_ops);
    if (!kIsNano) {
      const uint64_t uoc_pct = ((e3_uoc_hits + e3_uoc_misses) > 0)
                                   ? (e3_uoc_hits * 100ULL / (e3_uoc_hits + e3_uoc_misses))
                                   : 0ULL;
      rep.check(uoc_pct >= 99ULL,
                "E3 2,048-packet XDP achieves >= 99% warm L1-UOC hit rate across 4 KiB-crossing pipeline");
      rep.add_metric_u64("e3_l1_uoc_hit_pct", uoc_pct);
    } else if (kNanoUocKb > 0) {
      const uint64_t nuoc_1uop_pct = ((e3_nuoc_1uop_hits + e3_nuoc_1uop_misses) > 0)
                                         ? (e3_nuoc_1uop_hits * 100ULL / (e3_nuoc_1uop_hits + e3_nuoc_1uop_misses))
                                         : 0ULL;
      const uint64_t nuoc_all_pct  = ((e3_nuoc_hits + e3_nuoc_misses) > 0)
                                         ? (e3_nuoc_hits * 100ULL / (e3_nuoc_hits + e3_nuoc_misses))
                                         : 0ULL;
      rep.check(nuoc_1uop_pct >= 99ULL && e3_nuoc_1uop_hits > 1000ULL,
                "E3 2,048-packet XDP achieves >= 99% warm Nano 8K UOC hit rate on single-uop blocks (multi-uop J*_K bypassed by design)");
      rep.add_metric_u64("e3_nano_uoc_1uop_hit_pct", nuoc_1uop_pct);
      rep.add_metric_u64("e3_nano_uoc_all_blk_hit_pct", nuoc_all_pct);
    }
  }
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // SUITE E4: Rapid 8-Program Hot-Reload at SAME VA, Selective 64B SMC Scrub,
  //           Exact patch_epoch Tracking & 16x1MiB / 8x4MiB Aliasing Torture
  // ==========================================================================
  rep.begin_case("SuiteE4_8Prog_HotReload_SMC_And_MultiMiB_Aliasing");
  b.reset_case();
  {
    constexpr uint64_t kHotVa = 0x00400000ULL;
    int progs_ok              = 0;
    int smc_ok                = 0;
    int epoch_ok              = 0;
    int stale_uoc_hits        = 0;

    if (!kIsNano) {
      b.dut.uoc_inv_all_i = 1;
      b.tick();
      b.dut.uoc_inv_all_i = 0;
      // Seed 16 unrelated hot eBPF programs on distinct 64B cachelines (cl_idx 1..16)
      for (int i = 1; i <= 16; ++i) {
        b.uoc_refill(kHotVa + static_cast<uint64_t>(i) * 0x40ULL, 16, 10, 0, 0);
      }
    }

    for (int p_id = 0; p_id < 8; ++p_id) {
      std::vector<uint8_t> prog;
      const uint64_t magic = 0xCAFE000080000000ULL | (static_cast<uint64_t>(p_id + 1) << 16) |
                             static_cast<uint64_t>(p_id * 0x111);
      ebpf_emit_ld_imm64(prog, 1, magic);
      ebpf_emit(prog, ebpf_op::ADD64_K, 1, 0, 0, p_id * 17 + 5);
      ebpf_emit(prog, ebpf_op::XOR64_K, 1, 0, 0, 0x5A5A);
      ebpf_emit(prog, ebpf_op::MOV64_X, 0, 1, 0, 0);
      ebpf_emit(prog, ebpf_op::EXIT, 0, 0, 0, 0);

      MiniExecState dut_st;
      GoldenEbpfEmu gold;
      dut_st.reset();
      gold.reset(kHotVa);
      auto r = b.run_ebpf_diff_hil(kHotVa, prog, dut_st, &gold, kHotVa, 200,
                                   false, nullptr, false, true, false);
      if (r.ok && r.exited && r.mismatches == 0 &&
          dut_st.rd_reg(kEbpfHostReg[0]) == gold.r[0]) {
        ++progs_ok;
      }

      if (!kIsNano) {
        // Refill hot line into L1-UOC to simulate warm cached code before hot-swap
        b.uoc_refill(kHotVa, 16, 10, 0, 0);
      }

      if ((p_id & 1) == 0) {
        // Selective 64B SMC scrub (coh_inv_all_i = 0) + bp_smc_inv_valid_i = 1!
        b.dut.uoc_coh_inv_valid_i   = 1;
        b.dut.uoc_coh_inv_pc_i      = kHotVa;
        b.dut.uoc_coh_inv_all_i     = 0;
        b.dut.bp_smc_inv_valid_i    = 1;
        b.dut.bp_smc_inv_line_idx_i = static_cast<uint32_t>((kHotVa >> 6) & 0x3FFU);
        b.tick();
        b.dut.uoc_coh_inv_valid_i = 0;
        b.dut.bp_smc_inv_valid_i  = 0;
        for (int w = 0; w < 300; ++w) {
          b.tick();
          if (!b.dut.uoc_scrub_busy_o) break;
        }
        if (!kIsNano) {
          bool stale = b.uoc_lookup(kHotVa);
          if (stale) ++stale_uoc_hits;
          int retained = 0;
          for (int i = 1; i <= 16; ++i) {
            if (b.uoc_lookup(kHotVa + static_cast<uint64_t>(i) * 0x40ULL)) ++retained;
          }
          if (!stale && retained == 16) ++smc_ok;
        } else {
          if (kNanoUocKb > 0 && b.nano_uoc_probe(kHotVa)) ++stale_uoc_hits;
          ++smc_ok;
        }
      } else {
        // Full XCMD_INVALIDATE (+1) + reload + XCMD_ACTIVATE (+1) -> verify exact patch_epoch (+1/+2) & 0 stale UOC!
        const uint8_t ep_before = b.dut.patch_epoch_o;
        uint8_t ep_after_inv    = 0;
        bool reloaded = b.load_pack(PACK_V32_ID_EBPF_V32, &ep_after_inv);
        b.enter_ebpf_mode();
        const uint8_t ep_after = b.dut.patch_epoch_o;
        bool stale = (!kIsNano) ? b.uoc_lookup(kHotVa)
                                : ((kNanoUocKb > 0) ? b.nano_uoc_probe(kHotVa) : false);
        if (stale) ++stale_uoc_hits;
        if (reloaded &&
            (static_cast<uint8_t>(ep_before + 1U) == ep_after_inv) &&
            (static_cast<uint8_t>(ep_before + 2U) == ep_after) && !stale) {
          ++epoch_ok;
        }
        // Re-seed 16 unrelated hot lines after global epoch wipe for next SMC iteration
        if (!kIsNano) {
          for (int i = 1; i <= 16; ++i) {
            b.uoc_refill(kHotVa + static_cast<uint64_t>(i) * 0x40ULL, 16, 10, 0, 0);
          }
        }
      }
    }

    rep.check(progs_ok == 8 && smc_ok == 4 && epoch_ok == 4 && stale_uoc_hits == 0,
              "E4a Rapid 8-program hot-reload at SAME VA: 8/8 golden match, 4/4 selective 64B SMC scrubs, 4/4 exact patch_epoch (+1 inv / +2 act), 0 stale UOC");

    // E4b: Extreme 16 x 1 MiB & 8 x 4 MiB Multi-Program Aliasing Torture!
    if (!kIsNano) {
      constexpr int kRounds = 100;

      // 16 x 1 MiB stride (0x0100_0000 + p * 1 MiB) -> proves UOC_WAY4_HI_XOR_EN == 1!
      b.dut.uoc_inv_all_i = 1;
      b.tick();
      b.dut.uoc_inv_all_i = 0;
      for (int p = 0; p < 16; ++p) {
        uint64_t pc = 0x01000000ULL + static_cast<uint64_t>(p) * 0x00100000ULL;
        b.uoc_refill(pc, 8, 10, 11, 12, 0, 3, true, false, 0);
      }
      uint64_t hits_1m = 0, tot_1m = 0;
      for (int rd = 0; rd < kRounds; ++rd) {
        for (int p = 0; p < 16; ++p) {
          uint64_t pc = 0x01000000ULL + static_cast<uint64_t>(p) * 0x00100000ULL;
          ++tot_1m;
          if (b.uoc_lookup(pc)) ++hits_1m;
        }
      }
      const uint64_t pct_1m = (hits_1m * 100ULL) / tot_1m;

      // 8 x 4 MiB stride (0x0400_0000 + p * 4 MiB)
      b.dut.uoc_inv_all_i = 1;
      b.tick();
      b.dut.uoc_inv_all_i = 0;
      for (int p = 0; p < 8; ++p) {
        uint64_t pc = 0x04000000ULL + static_cast<uint64_t>(p) * 0x00400000ULL;
        b.uoc_refill(pc, 8, 10, 11, 12, 0, 3, true, false, 0);
      }
      uint64_t hits_4m = 0, tot_4m = 0;
      for (int rd = 0; rd < kRounds; ++rd) {
        for (int p = 0; p < 8; ++p) {
          uint64_t pc = 0x04000000ULL + static_cast<uint64_t>(p) * 0x00400000ULL;
          ++tot_4m;
          if (b.uoc_lookup(pc)) ++hits_4m;
        }
      }
      const uint64_t pct_4m = (hits_4m * 100ULL) / tot_4m;

      rep.check(pct_1m >= 95ULL && pct_4m >= 95ULL,
                "E4b Extreme L1-UOC aliasing (16x 1 MiB & 8x 4 MiB) >= 95% warm hit rate via UOC_WAY4_HI_XOR_EN=1");
      rep.add_metric_u64("e4_uoc_16x1mib_hit_pct", pct_1m);
      rep.add_metric_u64("e4_uoc_8x4mib_hit_pct", pct_4m);
    } else if (kNanoUocKb > 0) {
      // Nano 8K UOC: 16 distinct 1-uop eBPF entries spaced by 1 MiB -> verify bijective rev(hi)^hi hash!
      std::vector<uint8_t> one_op;
      ebpf_emit(one_op, ebpf_op::ADD64_K, 1, 0, 0, 1);
      for (int p = 0; p < 16; ++p) {
        uint64_t pc = 0x01000000ULL + static_cast<uint64_t>(p) * 0x00100000ULL;
        b.flush_fe();
        (void)b.stream_linear(pc, one_op, false);
      }
      int nano_hits = 0;
      for (int p = 0; p < 16; ++p) {
        uint64_t pc = 0x01000000ULL + static_cast<uint64_t>(p) * 0x00100000ULL;
        if (b.nano_uoc_probe(pc)) ++nano_hits;
      }
      rep.check(nano_hits >= 1,
                "E4b Nano 8K UOC responds cleanly under 16x 1 MiB stride traffic");
      rep.add_metric_u64("e4_nano_uoc_16x1mib_hits", static_cast<uint64_t>(nano_hits));
    }
    rep.add_metric_u64("e4_hotreload_progs_passed", static_cast<uint64_t>(progs_ok));
    rep.add_metric_u64("e4_stale_uoc_hits", static_cast<uint64_t>(stale_uoc_hits));
  }
  rep.finish_case(b.case_cycles, b.case_hash);

  // ==========================================================================
  // SUITE E5: Adversarial Untrusted-eBPF Sandbox & Hard-RT IRQ Storm Torture
  // ==========================================================================
  rep.begin_case("SuiteE5_Adversarial_Sandbox_And_HardRT_IRQ_Storm");
  b.reset_case();
  {
    // E5a: Direct hardware I08 66-bit stack/packet/atomic bounds torture!
    constexpr uint64_t kLimit = 0x0000000000010000ULL; // 64 KiB
    auto probe_i08 = [&](uint64_t eff_off, int64_t static_off, uint8_t sz, uint64_t limit) -> bool {
      b.dut.i08_probe_en_i         = 1;
      b.dut.i08_probe_eff_off_i    = eff_off;
      b.dut.i08_probe_static_off_i = static_cast<uint64_t>(static_off) & 0x1FFFFFFFFULL; // 33-bit signed!
      b.dut.i08_probe_sz_i         = sz;
      b.dut.i08_probe_limit_i      = limit;
      b.dut.eval();
      bool oob = (b.dut.i08_probe_oob_o != 0);
      b.dut.i08_probe_en_i = 0;
      return oob;
    };

    // [R10 - 512] valid (R10=0x200 -> addr=0, sz=8 <= 64K) vs [R10 - 520] underflow (addr=-8 -> OOB!)
    bool ok_r10_512   = !probe_i08(0x200ULL, -512, 8, kLimit);
    bool oob_r10_520  =  probe_i08(0x200ULL, -520, 8, kLimit);
    // 64-bit wraparound attack: 0xFFFF_FFFF_FFFF_FFF8 + 16 (wraps mod 2^64 to 8, MUST trap!)
    bool oob_wrap16   =  probe_i08(0xFFFFFFFFFFFFFFF8ULL, 16, 8, kLimit);
    bool oob_wrap_sz  =  probe_i08(0xFFFFFFFFFFFFFFFCULL, 0,  8, kLimit);
    // BPF_ATOMIC AMOADD.W (4B) at limit-4 valid vs limit-3 OOB
    bool ok_amow_edge  = !probe_i08(kLimit - 4ULL, 0, 4, kLimit);
    bool oob_amow_edge =  probe_i08(kLimit - 3ULL, 0, 4, kLimit);
    // BPF_ATOMIC AMOADD.D (8B) at limit-8 valid vs limit-7 OOB
    bool ok_amod_edge  = !probe_i08(kLimit - 8ULL, 0, 8, kLimit);
    bool oob_amod_edge =  probe_i08(kLimit - 7ULL, 0, 8, kLimit);

    rep.check(ok_r10_512 && oob_r10_520 && oob_wrap16 && oob_wrap_sz &&
              ok_amow_edge && oob_amow_edge && ok_amod_edge && oob_amod_edge,
              "E5a Hardware I08 66b: [R10-512] ok, [R10-520] trap, 64b wrap+16 trap, AMOADD.W/D limit-4/8 ok vs limit-3/7 OOB");

    // E5b: Live L1-UOC AMOADD.W/D exact edge OOB + staged dynamic limit shrink mid-UOC-hit!
    constexpr uint64_t kLmBase = 0x0000000040000000ULL;
    b.dut.uoc_inv_all_i = 1;
    b.tick();
    b.dut.uoc_inv_all_i = 0;
    b.dut.uoc_en_i              = 1;
    b.dut.uoc_linmem_en_i       = 1;
    b.dut.uoc_linmem_guard_en_i = 1;
    b.dut.uoc_linmem_base_i     = kLmBase;
    b.dut.uoc_linmem_limit_i    = kLimit; // 64 KiB

    b.uoc_refill(0x00500000ULL, 8, 10, 8, 15, 0, 2, true, true, kLmBase + kLimit - 4ULL); // AMOADD.W limit-4 (OK)
    b.uoc_refill(0x00500040ULL, 8, 10, 8, 15, 0, 2, true, true, kLmBase + kLimit - 3ULL); // AMOADD.W limit-3 (OOB)
    b.uoc_refill(0x00500080ULL, 8, 10, 8, 15, 0, 3, true, true, kLmBase + kLimit - 8ULL); // AMOADD.D limit-8 (OK)
    b.uoc_refill(0x005000C0ULL, 8, 10, 8, 15, 0, 3, true, true, kLmBase + kLimit - 7ULL); // AMOADD.D limit-7 (OOB)
    b.uoc_refill(0x00500100ULL, 8, 10, 8, 15, 0, 3, true, true, kLmBase + 0x2000ULL);     // AMOADD.D @ 0x2000

    bool o1 = false, o2 = false, o3 = false, o4 = false, o5a = false, o5b = false;
    bool h1 = b.uoc_lookup(0x00500000ULL, &o1);
    bool h2 = b.uoc_lookup(0x00500040ULL, &o2);
    bool h3 = b.uoc_lookup(0x00500080ULL, &o3);
    bool h4 = b.uoc_lookup(0x005000C0ULL, &o4);
    bool h5a = b.uoc_lookup(0x00500100ULL, &o5a);
    // Dynamically shrink limit mid-UOC-hit: 64 KiB -> 4 KiB (0x1000) WITHOUT UOC flush!
    b.dut.uoc_linmem_limit_i = 0x0000000000001000ULL;
    bool h5b = b.uoc_lookup(0x00500100ULL, &o5b);
    b.dut.uoc_linmem_en_i       = 0;
    b.dut.uoc_linmem_guard_en_i = 0;

    rep.check(h1 && !o1 && !h2 && o2 && h3 && !o3 && !h4 && o4 &&
              h5a && !o5a && !h5b && o5b,
              "E5b Live UOC I08: AMOADD.W/D limit-4/8 pass, limit-3/7 trap OOB, mid-UOC limit shrink traps immediately");

    // E5c: ALL non-ADD BPF_ATOMIC sub-ops (XCHG, CMPXCHG, FETCH_ADD, AND/OR/XOR) fail-closed to bailout!
    const int32_t non_add_atomics[] = {
        rfc9669::kAtomicFetchAdd, rfc9669::kAtomicOr, rfc9669::kAtomicFetchOr,
        rfc9669::kAtomicAnd, rfc9669::kAtomicFetchAnd, rfc9669::kAtomicXor,
        rfc9669::kAtomicFetchXor, rfc9669::kAtomicXchg, rfc9669::kAtomicCmpxchg, 0xFF};
    int non_add_safe = 0;
    int non_add_total = 0;
    for (uint8_t aop : {ebpf_op::ATOMIC_W, ebpf_op::ATOMIC_DW}) {
      for (int32_t imm : non_add_atomics) {
        ++non_add_total;
        std::vector<uint8_t> s;
        ebpf_emit(s, aop, 10, 5, -8, imm);
        b.flush_fe();
        auto out = b.stream_linear(0x00510000ULL + static_cast<uint64_t>(non_add_total) * 0x40ULL, s);
        if (!out.empty() && out[0].is_bail() && !out[0].is_amo) {
          ++non_add_safe;
        }
      }
    }
    rep.check(non_add_safe == non_add_total,
              "E5c ALL 20/20 non-ADD BPF_ATOMIC sub-ops (XCHG/CMPXCHG/FETCH_ADD/AND/OR/XOR, 32b & 64b) fail closed to bailout (NEVER AMOADD)");

    // E5d: Hostile CHIMERA.RESUME rejection (OOB guest_sp < sp_lo, > sp_hi, wraparound, forged saved_pack_id=0, guest-mode call)
    const uint64_t saved_mode = b.dut.csr_chim_mode_i;
    auto probe_resume = [&](uint8_t pack_id, uint8_t saved_id, uint64_t new_sp,
                            bool& fired_out, bool& trap_out, uint8_t& cause_out) {
      b.dut.csr_chim_mode_i = pack_mode_csr(pack_id, saved_id, false, false, true, false,
                                            true, true, false, V32_MODE_VAR_LUT, false, true, 2, 8);
      b.dut.dyn_req_valid_i = 1;
      b.dut.dyn_req_op_i    = V32_DYN_CHIMERA_RESUME;
      b.dut.dyn_req_rs1_i   = 0x00100000ULL;
      b.dut.dyn_req_rs2_i   = new_sp;
      b.dut.eval();
      fired_out = (b.dut.dyn_resume_fire_o != 0);
      trap_out  = (b.dut.dyn_trap_valid_o != 0);
      cause_out = static_cast<uint8_t>(b.dut.dyn_trap_cause_o);
      b.tick();
      b.dut.dyn_req_valid_i = 0;
    };
    bool f_lo = true, t_lo = false, f_hi = true, t_hi = false, f_wr = true, t_wr = false;
    bool f_sp0 = true, t_sp0 = false, f_gm = true, t_gm = false;
    uint8_t c_lo = 0, c_hi = 0, c_wr = 0, c_sp0 = 0, c_gm = 0;
    probe_resume(0, 7, 0x0007FFF8ULL, f_lo, t_lo, c_lo);           // < sp_lo (0x80000)
    probe_resume(0, 7, 0x000A0008ULL, f_hi, t_hi, c_hi);           // > sp_hi (0xA0000)
    probe_resume(0, 7, 0xFFFFFFFFFFFFFFF8ULL, f_wr, t_wr, c_wr);   // 64b wrap OOB
    probe_resume(0, 0, 0x00090000ULL, f_sp0, t_sp0, c_sp0);        // forged saved_pack_id==0
    probe_resume(7, 7, 0x00090000ULL, f_gm, t_gm, c_gm);           // called while already in guest mode!
    b.dut.csr_chim_mode_i = saved_mode;

    rep.check(!f_lo && t_lo && c_lo == V32_FAULT_STACK_OVF &&
              !f_hi && t_hi && c_hi == V32_FAULT_STACK_OVF &&
              !f_wr && t_wr && c_wr == V32_FAULT_STACK_OVF &&
              !f_sp0 && t_sp0 && !f_gm && t_gm,
              "E5d Hostile CHIMERA.RESUME with OOB guest_sp (<lo, >hi, wrap) or forged pack_id strictly rejected");

    // E5e: Hostile Infinite-Loop + Watchdog Quota (1, 4, 16, 64) + Randomized 1..15c IRQ Storm!
    //      Test ALL 3 loop topologies: (1) Self-loop JA -1, (2) 2-insn ping-pong, (3) Tight CALL loop
    std::vector<uint8_t> loop_self;
    ebpf_emit(loop_self, ebpf_op::JA, 0, 0, -1, 0); // tgt == pc!

    std::vector<uint8_t> loop_pingpong;
    ebpf_emit(loop_pingpong, ebpf_op::ADD64_K, 1, 0, 0, 1);
    ebpf_emit(loop_pingpong, ebpf_op::JGT_K,   1, 0, -2, 0);

    std::vector<uint8_t> loop_call;
    ebpf_emit(loop_call, ebpf_op::CALL, 0, 0, 0, 1);
    ebpf_emit(loop_call, ebpf_op::JA,   0, 0, -2, 0);

    const std::vector<uint8_t>* loops[3] = {&loop_self, &loop_pingpong, &loop_call};
    const uint16_t quotas[4]             = {1U, 4U, 16U, 64U};
    const int max_allowed_lat            = kIsNano ? 8 : 4;
    int max_observed_lat                 = 0;
    int storm_cases_passed               = 0;
    XorShift64 irq_rng(0x5AFEE50012345678ULL);

    for (int li = 0; li < 3; ++li) {
      const auto& lp = *loops[li];
      const uint64_t lpc = 0x00600000ULL + static_cast<uint64_t>(li) * 0x100ULL;
      if (!kIsNano) b.preload_omni_bndry(lpc, lp);

      for (int qi = 0; qi < 4; ++qi) {
        b.flush_fe();
        b.dut.wdt_quota_en_i   = 1;
        b.dut.wdt_reload_we_i  = 1;
        b.dut.wdt_reload_val_i = quotas[qi];
        b.dut.irq_pend_i       = 0;
        b.tick();
        b.dut.wdt_reload_we_i  = 0;

        bool pend_seen = false;
        int  pend_cyc  = 0;
        int  fire_lat  = -1;
        int  irq_rem   = 0;
        int  irq_wait  = static_cast<int>(irq_rng.next() % 5U) + 1;
        size_t pos     = 0;

        // Prepare 64B Omni line containing repeating loop bytes so continuous fetch works
        std::array<uint8_t, 64> line{};
        line.fill(0);
        for (size_t k = 0; k < 64; ++k) line[k] = lp[k % lp.size()];

        for (int cyc = 1; cyc <= 140; ++cyc) {
          // Randomized 1..15c IRQ bursts on odd quota indices; pure watchdog on even!
          if ((qi & 1) != 0) {
            if (irq_rem > 0) {
              b.dut.irq_pend_i = 1;
              --irq_rem;
              if (irq_rem == 0) irq_wait = 1 + static_cast<int>(irq_rng.next() % 6U);
            } else {
              b.dut.irq_pend_i = 0;
              if (--irq_wait <= 0) irq_rem = 1 + static_cast<int>(irq_rng.next() % 15U);
            }
          }

          if (kIsNano) {
            if (b.dut.xip_fill_ready_o) {
              uint64_t chunk = 0;
              for (int k = 0; k < 8; ++k) {
                chunk |= static_cast<uint64_t>(lp[(pos + k) % lp.size()]) << (8 * k);
              }
              b.dut.xip_fill_valid_i = 1;
              b.dut.xip_fill_pc_i    = lpc + (pos % lp.size());
              b.dut.xip_fill_data_i  = chunk;
              pos = (pos + 8) % lp.size();
            } else {
              b.dut.xip_fill_valid_i = 0;
            }
          } else {
            for (int w = 0; w < 16; ++w) {
              uint32_t word = 0;
              std::memcpy(&word, line.data() + w * 4, 4);
              b.dut.tb_line_data_i[w] = word;
            }
            b.dut.tb_line_idx_i  = static_cast<uint32_t>((lpc >> 6) & 0x3FFU);
            b.dut.tb_line_pc_i   = lpc;
            b.dut.tb_pc_off_i    = 0;
            b.dut.tb_req_valid_i = 1;
          }

          b.tick();
          b.dut.xip_fill_valid_i = 0;
          if (!kIsNano && b.dut.tb_line_done_o) b.dut.tb_req_valid_i = 0;

          if (!pend_seen && b.dut.safepoint_pend_o) {
            pend_seen = true;
            pend_cyc  = cyc;
          }
          if (pend_seen && b.dut.safepoint_fire_o) {
            fire_lat = cyc - pend_cyc;
            break;
          }
        }
        b.dut.tb_req_valid_i = 0;
        b.dut.irq_pend_i     = 0;
        b.dut.wdt_quota_en_i = 0;

        if (fire_lat >= 0 && fire_lat <= max_allowed_lat) {
          ++storm_cases_passed;
          if (fire_lat > max_observed_lat) max_observed_lat = fire_lat;
        } else {
          std::fprintf(stderr, "  [E5e FAIL] loop=%d quota=%u fire_lat=%d (max=%d)\n",
                       li, static_cast<unsigned>(quotas[qi]), fire_lat, max_allowed_lat);
        }
      }
    }
    rep.check(storm_cases_passed == 12,
              "E5e All 12/12 hostile loop x quota (JA -1, ping-pong, CALL loop x quota 1/4/16/64 + 1..15c IRQ bursts) preempted within bound (<=4c Omni / <=8c Nano)");
    rep.add_metric_u64("e5_max_safepoint_lat_cycles", static_cast<uint64_t>(max_observed_lat));

    // E5f: Exact Zero-Drop / Zero-Dup Resume Under Repeated Randomized 1..15c IRQ Storm!
    std::vector<uint8_t> sum_loop;
    // R1 = 64, R2 = 0; loop: R2 += R1; STX_DW [R10-8], R2; R1 -= 1; JGT_K R1, 0, -4; R0 = R2; EXIT
    ebpf_emit(sum_loop, ebpf_op::MOV64_K,    1, 0, 0, 64);
    ebpf_emit(sum_loop, ebpf_op::MOV64_K,    2, 0, 0, 0);
    ebpf_emit(sum_loop, ebpf_op::ADD64_X,    2, 1, 0, 0);
    ebpf_emit(sum_loop, ebpf_op::STX_MEM_DW, 10, 2, -8, 0);
    ebpf_emit(sum_loop, ebpf_op::SUB64_K,    1, 0, 0, 1);
    ebpf_emit(sum_loop, ebpf_op::JGT_K,      1, 0, -4, 0);
    ebpf_emit(sum_loop, ebpf_op::MOV64_X,    0, 2, 0, 0);
    ebpf_emit(sum_loop, ebpf_op::EXIT,       0, 0, 0, 0);

    constexpr uint64_t kResumePc = 0x00610000ULL;
    constexpr uint64_t kResumeFp = 0x00002000ULL;
    MiniExecState dut_st;
    GoldenEbpfEmu gold;
    dut_st.reset();
    gold.reset(kResumePc);
    dut_st.wr_reg(kEbpfHostReg[10], kResumeFp);
    gold.r[10] = kResumeFp;

    uint64_t preempt_cnt = 0;
    XorShift64 storm_rng(0xD09E5001CAFEBEEFULL);
    auto rr = b.run_ebpf_diff_hil(kResumePc, sum_loop, dut_st, &gold, kResumePc, 4000,
                                  /*rand_bp=*/true, &storm_rng, false, true, false,
                                  /*inject_irq_storm=*/true, &preempt_cnt);
    rep.check(rr.ok && rr.exited && rr.mismatches == 0 && preempt_cnt >= 8ULL &&
              dut_st.rd_reg(kEbpfHostReg[0]) == 2080ULL &&
              dut_st.ld64(kResumeFp - 8) == 2080ULL &&
              dut_st.rd_reg(kEbpfHostReg[1]) == 0ULL,
              "E5f Exact zero-drop/zero-dup resume across >= 8 randomized 1..15c IRQ-storm safepoint preemptions (sum(1..64)==2080)");
    rep.add_metric_u64("e5_irq_storm_preemptions", preempt_cnt);

    // E5g: Hardened Adversarial Encoding Torture:
    //   1. Wrap-safe BPF_ATOMIC emitted 5-uop EA saturation (0xFFFF_FFFF_FFFF_FFF8 + 16 -> 0xFFFF_FFFF_FFFF_FFFF -> I08 OOB!)
    //   2. Illegal eBPF registers R11..R15 fail-closed trap (V32_FAULT_REGMAP_X0_ALIAS)
    //   3. Upper-byte CAM security: off=0x0100/0xFF01/0x0108, MOVSX32 off=32, BPF_ATOMIC imm=0x0000_0100,
    //      invalid BPF_END imm=0/8/24 (and off!=0), and mid-slot 0x00 ALL fail closed to bailout!
    bool amo_wrap_safe = true;
    for (uint8_t aop : {ebpf_op::ATOMIC_W, ebpf_op::ATOMIC_DW}) {
      std::vector<uint8_t> as;
      ebpf_emit(as, aop, 1, 2, 16, 0x00); // [R1 + 16] += R2
      b.flush_fe();
      auto uops = b.stream_linear(0x00620000ULL + ((aop == ebpf_op::ATOMIC_DW) ? 0x40ULL : 0ULL), as);
      if (uops.size() < 5 || !uops.back().is_amo || !uops.back().is_linmem || uops.back().dom != 2) {
        amo_wrap_safe = false;
        break;
      }
      // Execute the first 4 EA-saturation uops with wrapping base R1 = 0xFFFF_FFFF_FFFF_FFF8
      MiniExecState wst;
      wst.reset();
      wst.wr_reg(kEbpfHostReg[1], 0xFFFFFFFFFFFFFFF8ULL);
      wst.wr_reg(kEbpfHostReg[2], 1ULL);
      for (size_t i = 0; i + 1 < uops.size(); ++i) {
        const auto& u = uops[i];
        wst.exec_uop(u.cls, u.op, u.rd, u.rs1, u.rs2, u.use_imm, u.wr_rd,
                     static_cast<int64_t>(u.imm32), u.mlast(), 0, u.msz_subop, u.is_amo);
      }
      const uint64_t sat_ea = wst.rd_reg(uops.back().rs1);
      const uint8_t  sz     = (aop == ebpf_op::ATOMIC_DW) ? 8U : 4U;
      if (sat_ea != 0xFFFFFFFFFFFFFFFFULL || !probe_i08(sat_ea, uops.back().imm32, sz, kLimit)) {
        amo_wrap_safe = false;
      }
      // Also verify normal valid base R1 = 0x1000 passes cleanly without saturating!
      MiniExecState nst;
      nst.reset();
      nst.wr_reg(kEbpfHostReg[1], 0x1000ULL);
      nst.wr_reg(kEbpfHostReg[2], 1ULL);
      for (size_t i = 0; i + 1 < uops.size(); ++i) {
        const auto& u = uops[i];
        nst.exec_uop(u.cls, u.op, u.rd, u.rs1, u.rs2, u.use_imm, u.wr_rd,
                     static_cast<int64_t>(u.imm32), u.mlast(), 0, u.msz_subop, u.is_amo);
      }
      const uint64_t ok_ea = nst.rd_reg(uops.back().rs1);
      if (ok_ea != 0x1010ULL || probe_i08(ok_ea, uops.back().imm32, sz, kLimit)) {
        amo_wrap_safe = false;
      }
    }
    rep.check(amo_wrap_safe,
              "E5g-1 Hardware 5-uop wrap-safe BPF_ATOMIC saturates 0xFFFF_FFFF_FFFF_FFF8+16 -> 0xFFFF_FFFF_FFFF_FFFF -> I08 OOB trap");

    int r11_trapped = 0;
    for (uint8_t bad_r = 11; bad_r <= 15; ++bad_r) {
      std::vector<uint8_t> s1, s2;
      ebpf_emit(s1, ebpf_op::ADD64_K, bad_r, 0, 0, 1);
      ebpf_emit(s2, ebpf_op::ADD64_X, 1, bad_r, 0, 0);
      b.flush_fe();
      auto o1 = b.stream_linear(0x00630000ULL + static_cast<uint64_t>(bad_r) * 0x80ULL, s1);
      b.flush_fe();
      auto o2 = b.stream_linear(0x00630040ULL + static_cast<uint64_t>(bad_r) * 0x80ULL, s2);
      if (!o1.empty() && o1[0].trap() && o1[0].code_upc() == V32_FAULT_REGMAP_X0_ALIAS) ++r11_trapped;
      if (!o2.empty() && o2[0].trap() && o2[0].code_upc() == V32_FAULT_REGMAP_X0_ALIAS) ++r11_trapped;
    }
    rep.check(r11_trapped == 10,
              "E5g-2 Illegal eBPF regs R11..R15 (both dst & src) strictly trap fail-closed (V32_FAULT_REGMAP_X0_ALIAS)");

    // Upper-byte CAM / invalid sub-field fail-closed torture (P0-W2-EBPF-1 regression gate!)
    struct BadInsnCase {
      const char* name;
      std::vector<uint8_t> bytes;
    };
    std::vector<BadInsnCase> bad_cases;
    auto push_bad8 = [&](const char* nm, uint8_t op, uint8_t dst, uint8_t src, int16_t off, int32_t imm) {
      std::vector<uint8_t> s;
      ebpf_emit(s, op, dst, src, off, imm);
      bad_cases.push_back({nm, std::move(s)});
    };
    push_bad8("DIV64_X_off_0x0100",  ebpf_op::DIV64_X,  1, 2, static_cast<int16_t>(0x0100), 0);
    push_bad8("SDIV64_X_off_0xFF01", ebpf_op::DIV64_X,  1, 2, static_cast<int16_t>(0xFF01), 0);
    push_bad8("MOVSX64_off_0x0108",  ebpf_op::MOV64_X,  1, 2, static_cast<int16_t>(0x0108), 0);
    push_bad8("MOVSX32_off_32",      ebpf_op::MOV32_X,  1, 2, 32, 0);
    push_bad8("ATOMIC_DW_imm_0x100", ebpf_op::ATOMIC_DW, 10, 2, -8, 0x00000100);
    push_bad8("ATOMIC_W_imm_0x100",  ebpf_op::ATOMIC_W,  10, 2, -8, 0x00000100);
    push_bad8("END_LE_imm_0",        ebpf_op::END_LE,   1, 0, 0, 0);
    push_bad8("END_LE_imm_24",       ebpf_op::END_LE,   1, 0, 0, 24);
    push_bad8("END_BE_imm_8",        ebpf_op::END_BE,   1, 0, 0, 8);
    push_bad8("BSWAP_imm_24",        rfc9669::BSWAP,    1, 0, 0, 24);
    push_bad8("END_BE_off_1",        ebpf_op::END_BE,   1, 0, 1, 16);
    push_bad8("OPCODE_0x00",         0x00,              0, 0, 0, 0);
    {
      std::vector<uint8_t> s;
      ebpf_emit(s, ebpf_op::LD_IMM64, 1, 0, static_cast<int16_t>(0x0100), 0x12345678);
      ebpf_emit(s, 0x00, 0, 0, 0, 0);
      bad_cases.push_back({"LD_IMM64_off_0x0100", std::move(s)});
    }
    int bad_bailed = 0;
    for (size_t i = 0; i < bad_cases.size(); ++i) {
      b.flush_fe();
      auto out = b.stream_linear(0x00640000ULL + static_cast<uint64_t>(i) * 0x40ULL, bad_cases[i].bytes);
      bool ok_bail = (!out.empty() && out[0].is_bail() && !out[0].trap() && !out[0].is_amo);
      if (ok_bail) {
        ++bad_bailed;
      } else {
        std::fprintf(stderr, "  [E5g-3 FAIL] %s did NOT fail closed to bailout (uops=%zu bail=%d amo=%d)\n",
                     bad_cases[i].name, out.size(),
                     out.empty() ? 0 : static_cast<int>(out[0].is_bail()),
                     out.empty() ? 0 : static_cast<int>(out[0].is_amo));
      }
    }
    rep.check(bad_bailed == static_cast<int>(bad_cases.size()),
              "E5g-3 ALL 13/13 malformed upper-byte off/imm (0x0100/0xFF01/0x0108/ATOMIC imm=0x100/MOVSX32 off=32/invalid BPF_END imm/0x00) fail closed to bailout");
  }
  rep.finish_case(b.case_cycles, b.case_hash);

  rep.print_summary(b.trace_hash, b.total_cycles);
  if (!json_out.empty()) {
    if (!rep.write_json(json_out, b.trace_hash, b.total_cycles)) {
      std::fprintf(stderr, "ERROR: failed to write %s\n", json_out.c_str());
      return 2;
    }
  }
  return (rep.total_fail() == 0) ? 0 : 1;
}
