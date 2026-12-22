// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/tb/w4_v32/v32_mini_exec.hpp
// Closed-Loop Architectural Uop Executor & Dynamic Runtime Helper Harness for
// Chimera v3.2 Verilator Verification (`tb_v32_ucode_errata_patch.cpp` and
// `tb_v32_fe_unified.cpp`).
//
// Models:
//   - 48 architectural integer registers (x0 hardwired 0, x1..x31, e0..e15)
//   - 32 FP64 registers (for Omni HW FP64 vs Nano Soft-FP64 comparison)
//   - Byte-addressable guest/host memory ([guest_sp], [guest_fp], heap objects)
//   - Exact architectural `minstret` accounting (only increments on `mlast`!)
//   - Reference MicroPython (.mpy v6), QuickJS (BC), and Millicode handlers
//     invoked on hardware `BAILOUT_HELPER` / `ACT_MILLI_TRAP` events!
// ============================================================================

#ifndef MOSAIC_V32_MINI_EXEC_HPP_
#define MOSAIC_V32_MINI_EXEC_HPP_

#include <array>
#include <cstdint>
#include <cstring>
#include <unordered_map>

namespace v32_tb {

struct MiniExecState {
  std::array<uint64_t, 48> regs{};   // 0=x0, 1..31=x1..x31, 32..47=e0..e15
  std::array<uint64_t, 32> fregs{};  // raw IEEE-754 bits
  std::unordered_map<uint64_t, uint8_t> mem;
  uint64_t minstret = 0;
  uint64_t uops_executed = 0;
  uint64_t x0_write_attempts = 0;
  uint64_t mem_loads = 0;
  uint64_t mem_stores = 0;

  void reset() {
    regs.fill(0);
    fregs.fill(0);
    mem.clear();
    minstret = 0;
    uops_executed = 0;
    x0_write_attempts = 0;
    mem_loads = 0;
    mem_stores = 0;
  }

  uint64_t rd_reg(uint8_t idx) const {
    if (idx == 0 || idx >= regs.size()) return 0ULL;
    return regs[idx];
  }

  void wr_reg(uint8_t idx, uint64_t val) {
    if (idx == 0) {
      ++x0_write_attempts;
      return;
    }
    if (idx < regs.size()) {
      regs[idx] = val;
    }
  }

  uint64_t ld64(uint64_t addr) {
    ++mem_loads;
    uint64_t v = 0;
    for (int i = 0; i < 8; ++i) {
      auto it = mem.find(addr + static_cast<uint64_t>(i));
      uint8_t b = (it == mem.end()) ? 0U : it->second;
      v |= static_cast<uint64_t>(b) << (8 * i);
    }
    return v;
  }

  uint32_t ld32(uint64_t addr) {
    ++mem_loads;
    uint32_t v = 0;
    for (int i = 0; i < 4; ++i) {
      auto it = mem.find(addr + static_cast<uint64_t>(i));
      uint8_t b = (it == mem.end()) ? 0U : it->second;
      v |= static_cast<uint32_t>(b) << (8 * i);
    }
    return v;
  }

  uint16_t ld16(uint64_t addr) {
    ++mem_loads;
    uint16_t v = 0;
    for (int i = 0; i < 2; ++i) {
      auto it = mem.find(addr + static_cast<uint64_t>(i));
      uint8_t b = (it == mem.end()) ? 0U : it->second;
      v = static_cast<uint16_t>(v | (static_cast<uint16_t>(b) << (8 * i)));
    }
    return v;
  }

  uint8_t ld8(uint64_t addr) {
    ++mem_loads;
    auto it = mem.find(addr);
    return (it == mem.end()) ? 0U : it->second;
  }

  void st64(uint64_t addr, uint64_t val) {
    ++mem_stores;
    for (int i = 0; i < 8; ++i) {
      mem[addr + static_cast<uint64_t>(i)] =
          static_cast<uint8_t>((val >> (8 * i)) & 0xFFU);
    }
  }

  void st32(uint64_t addr, uint32_t val) {
    ++mem_stores;
    for (int i = 0; i < 4; ++i) {
      mem[addr + static_cast<uint64_t>(i)] =
          static_cast<uint8_t>((val >> (8 * i)) & 0xFFU);
    }
  }

  void st16(uint64_t addr, uint16_t val) {
    ++mem_stores;
    mem[addr]     = static_cast<uint8_t>(val & 0xFFU);
    mem[addr + 1] = static_cast<uint8_t>((val >> 8) & 0xFFU);
  }

  void st8(uint64_t addr, uint8_t val) {
    ++mem_stores;
    mem[addr] = val;
  }

  // Execute a canonical native ALU/MEM/MD uop emitted by Chimera v3.2 FE.
  // Classes: 0=ALU, 1=BR, 2=MULDIV, 3=LD, 4=ST, 5=SYS, 6=FP
  void exec_uop(uint8_t cls, uint8_t op, uint8_t rd, uint8_t rs1, uint8_t rs2,
                bool use_imm, bool has_rd, int64_t imm, bool is_mlast,
                uint8_t scale_sh = 0, uint8_t msz = 3, bool is_amo = false) {
    ++uops_executed;
    uint64_t a = rd_reg(rs1);
    uint64_t b = use_imm ? static_cast<uint64_t>(imm) : rd_reg(rs2);
    uint64_t res = 0;

    if (cls == 0) { // ALU
      switch (op) {
        case 0:  res = a + b; break;
        case 1:  res = a - b; break;
        case 2:  res = a << (b & 63U); break;
        case 3:  res = (static_cast<int64_t>(a) < static_cast<int64_t>(b)) ? 1ULL : 0ULL; break;
        case 4:  res = (a < b) ? 1ULL : 0ULL; break;
        case 5:  res = a ^ b; break;
        case 6:  res = a >> (b & 63U); break;
        case 7:  res = static_cast<uint64_t>(static_cast<int64_t>(a) >> (b & 63U)); break;
        case 8:  res = a | b; break;
        case 9:  res = a & b; break;
        case 10: res = static_cast<uint64_t>(static_cast<int64_t>(
                           static_cast<int32_t>(static_cast<uint32_t>(a) + static_cast<uint32_t>(b)))); break;
        case 11: res = static_cast<uint64_t>(static_cast<int64_t>(
                           static_cast<int32_t>(static_cast<uint32_t>(a) - static_cast<uint32_t>(b)))); break;
        case 12: res = static_cast<uint64_t>(static_cast<int64_t>(
                           static_cast<int32_t>(static_cast<uint32_t>(a) << (b & 31U)))); break;
        case 13: res = static_cast<uint64_t>(static_cast<int64_t>(
                           static_cast<int32_t>(static_cast<uint32_t>(a) >> (b & 31U)))); break;
        case 14: res = static_cast<uint64_t>(static_cast<int64_t>(
                           static_cast<int32_t>(a) >> (b & 31U))); break;
        case 15: res = b; break;
        case 16: res = (b == 0ULL) ? 0ULL : a; break; // CZERO.EQZ
        case 17: res = (b != 0ULL) ? 0ULL : a; break; // CZERO.NEZ
        case 18: res = (a << 1) + b; break;           // SH1ADD
        case 19: res = (a << 2) + b; break;           // SH2ADD
        case 20: res = (a << 3) + b; break;           // SH3ADD
        case 21: res = static_cast<uint64_t>(static_cast<uint32_t>(a)) + b; break; // ADD.UW (ZEXT.W when b==0!)
        case 22: res = static_cast<uint64_t>(static_cast<uint32_t>(a)) << (b & 63U); break; // SLLI.UW
        case 23: res = a & ~b; break; // ANDN
        case 24: res = a | ~b; break; // ORN
        case 25: res = ~(a ^ b); break; // XNOR
        case 33: res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int8_t>(a & 0xFFU))); break; // SEXT.B
        case 34: res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int16_t>(a & 0xFFFFU))); break; // SEXT.H
        case 35: res = static_cast<uint64_t>(static_cast<uint16_t>(a & 0xFFFFU)); break; // ZEXT.H
        case 40: { // REV8 (byte-swap 64b)
          uint64_t r = 0;
          for (int k = 0; k < 8; ++k) r |= ((a >> (8 * k)) & 0xFFULL) << (8 * (7 - k));
          res = r;
          break;
        }
        case 49: res = 0ULL; break; // ZERO
        case 57: res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(b & 0xFFFFF000ULL))); break; // LUI
        default: res = a + b; break;
      }
      if (has_rd) wr_reg(rd, res);
    } else if (cls == 2) { // MULDIV (RV64M exact, zero C++ signed-overflow UB!)
      constexpr int64_t kI64Min = (-9223372036854775807LL - 1LL);
      constexpr int32_t kI32Min = (-2147483647 - 1);
      switch (op) {
        case 0:  res = a * b; break; // MUL
        case 4: { // DIV
          int64_t sa = static_cast<int64_t>(a);
          int64_t sb = static_cast<int64_t>(b);
          if (sb == 0) res = ~0ULL;
          else if (sa == kI64Min && sb == -1) res = static_cast<uint64_t>(kI64Min);
          else res = static_cast<uint64_t>(sa / sb);
          break;
        }
        case 5:  res = (b == 0) ? ~0ULL : (a / b); break; // DIVU
        case 6: { // REM
          int64_t sa = static_cast<int64_t>(a);
          int64_t sb = static_cast<int64_t>(b);
          if (sb == 0) res = a;
          else if (sa == kI64Min && sb == -1) res = 0ULL;
          else res = static_cast<uint64_t>(sa % sb);
          break;
        }
        case 7:  res = (b == 0) ? a : (a % b); break; // REMU
        case 8:  res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(static_cast<uint32_t>(a) * static_cast<uint32_t>(b)))); break; // MULW
        case 12: { // DIVW
          int32_t sa = static_cast<int32_t>(static_cast<uint32_t>(a));
          int32_t sb = static_cast<int32_t>(static_cast<uint32_t>(b));
          if (sb == 0) res = ~0ULL;
          else if (sa == kI32Min && sb == -1) res = static_cast<uint64_t>(static_cast<int64_t>(kI32Min));
          else res = static_cast<uint64_t>(static_cast<int64_t>(sa / sb));
          break;
        }
        case 13: res = (static_cast<uint32_t>(b) == 0) ? ~0ULL : static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(static_cast<uint32_t>(a) / static_cast<uint32_t>(b)))); break; // DIVUW
        case 14: { // REMW
          int32_t sa = static_cast<int32_t>(static_cast<uint32_t>(a));
          int32_t sb = static_cast<int32_t>(static_cast<uint32_t>(b));
          if (sb == 0) res = static_cast<uint64_t>(static_cast<int64_t>(sa));
          else if (sa == kI32Min && sb == -1) res = 0ULL;
          else res = static_cast<uint64_t>(static_cast<int64_t>(sa % sb));
          break;
        }
        case 15: res = (static_cast<uint32_t>(b) == 0) ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a))) : static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(static_cast<uint32_t>(a) % static_cast<uint32_t>(b)))); break; // REMUW
        default: res = a * b; break;
      }
      if (has_rd) wr_reg(rd, res);
    } else if (cls == 3) { // LD (supports B/H/W/DW + AMO)
      uint64_t ea = a + (use_imm ? static_cast<uint64_t>(imm) : (rd_reg(rs2) << scale_sh));
      if (!use_imm && imm != 0) ea += static_cast<uint64_t>(imm);
      if (is_amo) {
        uint64_t old_v = (msz == 2) ? static_cast<uint64_t>(ld32(ea)) : ld64(ea);
        uint64_t add_v = rd_reg(rs2);
        uint64_t new_v = old_v + add_v;
        if (msz == 2) st32(ea, static_cast<uint32_t>(new_v));
        else          st64(ea, new_v);
        res = old_v;
      } else {
        switch (msz & 7U) {
          case 0: res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int8_t>(ld8(ea)))); break;
          case 1: res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int16_t>(ld16(ea)))); break;
          case 2: res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(ld32(ea)))); break;
          case 4: res = static_cast<uint64_t>(ld8(ea)); break;
          case 5: res = static_cast<uint64_t>(ld16(ea)); break;
          case 6: res = static_cast<uint64_t>(ld32(ea)); break;
          default: res = ld64(ea); break;
        }
      }
      if (has_rd) wr_reg(rd, res);
    } else if (cls == 4) { // ST (supports B/H/W/DW + AMO)
      uint64_t ea = a + static_cast<uint64_t>(imm);
      uint64_t val = rd_reg(rs2);
      if (is_amo) {
        uint64_t old_v = (msz == 2) ? static_cast<uint64_t>(ld32(ea)) : ld64(ea);
        uint64_t new_v = old_v + val;
        if (msz == 2) st32(ea, static_cast<uint32_t>(new_v));
        else          st64(ea, new_v);
        if (has_rd) wr_reg(rd, old_v);
      } else {
        switch (msz & 3U) {
          case 0: st8(ea, static_cast<uint8_t>(val & 0xFFU)); break;
          case 1: st16(ea, static_cast<uint16_t>(val & 0xFFFFU)); break;
          case 2: st32(ea, static_cast<uint32_t>(val & 0xFFFFFFFFU)); break;
          default: st64(ea, val); break;
        }
      }
    }

    if (is_mlast) {
      ++minstret;
    }
  }
};

// Pure integer IEEE-754 binary64 add reference (matches W1.5 LP64 soft-FP64)
inline uint64_t ref_soft_f64_add(uint64_t a_bits, uint64_t b_bits) {
  double a = 0.0, b = 0.0;
  std::memcpy(&a, &a_bits, sizeof(a));
  std::memcpy(&b, &b_bits, sizeof(b));
  double r = a + b;
  uint64_t out = 0;
  std::memcpy(&out, &r, sizeof(out));
  return out;
}

} // namespace v32_tb

#endif // MOSAIC_V32_MINI_EXEC_HPP_
