// ============================================================================
// calibration_common.h -- Shared RV64I+Zicsr independent reference oracle,
// instruction encoders, DUT drivers, and trace checkers for V-021..V-024
// (suite calibration-v1).
// ============================================================================

#ifndef MOSAIC_SIM_COMMON_CALIBRATION_COMMON_H_
#define MOSAIC_SIM_COMMON_CALIBRATION_COMMON_H_

#include <cstdint>
#include <cstdio>
#include <map>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

#include "Vmosaic_calibration_tb.h"
#include "sim_common.h"

namespace mosaic_calib {

constexpr uint64_t kResetVector   = 0x0000000080000000ULL;
constexpr uint64_t kRamBase       = 0x0000000080000000ULL;
constexpr uint64_t kTohostAddr    = 0x0000000000102000ULL;
constexpr uint64_t kUartBase      = 0x0000000000100000ULL;
constexpr uint64_t kMmioSeAddr    = 0x0000000000100010ULL;

constexpr uint16_t kCsrMstatus    = 0x300;
constexpr uint16_t kCsrMie        = 0x304;
constexpr uint16_t kCsrMtvec      = 0x305;
constexpr uint16_t kCsrMscratch   = 0x340;
constexpr uint16_t kCsrMepc       = 0x341;
constexpr uint16_t kCsrMcause     = 0x342;
constexpr uint16_t kCsrMtval      = 0x343;
constexpr uint16_t kCsrMip        = 0x344;

constexpr uint64_t kMstatusReset  = 0x0000000A00001800ULL;
constexpr uint64_t kMstatusWmask  = 0x0000000000001888ULL;
constexpr uint64_t kMstatusMie    = (1ULL << 3);
constexpr uint64_t kMstatusMpie   = (1ULL << 7);
constexpr uint64_t kMstatusMppM   = (3ULL << 11);

// ============================================================================
// RV64I + Zicsr Instruction Encoders
// ============================================================================

inline uint32_t EncR(uint8_t funct7, uint8_t rs2, uint8_t rs1, uint8_t funct3,
                     uint8_t rd, uint8_t opcode) {
  return (uint32_t(funct7 & 0x7F) << 25) | (uint32_t(rs2 & 0x1F) << 20) |
         (uint32_t(rs1 & 0x1F) << 15) | (uint32_t(funct3 & 0x7) << 12) |
         (uint32_t(rd & 0x1F) << 7) | uint32_t(opcode & 0x7F);
}

inline uint32_t EncI(int32_t imm12, uint8_t rs1, uint8_t funct3, uint8_t rd,
                     uint8_t opcode) {
  return (uint32_t(imm12 & 0xFFF) << 20) | (uint32_t(rs1 & 0x1F) << 15) |
         (uint32_t(funct3 & 0x7) << 12) | (uint32_t(rd & 0x1F) << 7) |
         uint32_t(opcode & 0x7F);
}

inline uint32_t EncS(int32_t imm12, uint8_t rs2, uint8_t rs1, uint8_t funct3,
                     uint8_t opcode) {
  uint32_t u = uint32_t(imm12) & 0xFFFU;
  return ((u >> 5) << 25) | (uint32_t(rs2 & 0x1F) << 20) |
         (uint32_t(rs1 & 0x1F) << 15) | (uint32_t(funct3 & 0x7) << 12) |
         ((u & 0x1FU) << 7) | uint32_t(opcode & 0x7F);
}

inline uint32_t EncB(int32_t offset, uint8_t rs2, uint8_t rs1, uint8_t funct3,
                     uint8_t opcode) {
  uint32_t u = uint32_t(offset);
  uint32_t b12   = (u >> 12) & 1U;
  uint32_t b11   = (u >> 11) & 1U;
  uint32_t b10_5 = (u >> 5) & 0x3FU;
  uint32_t b4_1  = (u >> 1) & 0xFU;
  return (b12 << 31) | (b10_5 << 25) | (uint32_t(rs2 & 0x1F) << 20) |
         (uint32_t(rs1 & 0x1F) << 15) | (uint32_t(funct3 & 0x7) << 12) |
         (b4_1 << 8) | (b11 << 7) | uint32_t(opcode & 0x7F);
}

inline uint32_t EncU(uint32_t imm20, uint8_t rd, uint8_t opcode) {
  return ((imm20 & 0xFFFFFU) << 12) | (uint32_t(rd & 0x1F) << 7) |
         uint32_t(opcode & 0x7F);
}

inline uint32_t EncJ(int32_t offset, uint8_t rd, uint8_t opcode) {
  uint32_t u = uint32_t(offset);
  uint32_t b20    = (u >> 20) & 1U;
  uint32_t b19_12 = (u >> 12) & 0xFFU;
  uint32_t b11    = (u >> 11) & 1U;
  uint32_t b10_1  = (u >> 1) & 0x3FFU;
  return (b20 << 31) | (b10_1 << 21) | (b11 << 20) | (b19_12 << 12) |
         (uint32_t(rd & 0x1F) << 7) | uint32_t(opcode & 0x7F);
}

inline uint32_t EncAddi(uint8_t rd, uint8_t rs1, int32_t imm) {
  return EncI(imm, rs1, 0x0, rd, 0x13);
}
inline uint32_t EncSlli(uint8_t rd, uint8_t rs1, uint8_t shamt) {
  return EncI(shamt & 0x3F, rs1, 0x1, rd, 0x13);
}
inline uint32_t EncAddiw(uint8_t rd, uint8_t rs1, int32_t imm) {
  return EncI(imm, rs1, 0x0, rd, 0x1B);
}
inline uint32_t EncAdd(uint8_t rd, uint8_t rs1, uint8_t rs2) {
  return EncR(0x00, rs2, rs1, 0x0, rd, 0x33);
}
inline uint32_t EncSub(uint8_t rd, uint8_t rs1, uint8_t rs2) {
  return EncR(0x20, rs2, rs1, 0x0, rd, 0x33);
}
inline uint32_t EncXor(uint8_t rd, uint8_t rs1, uint8_t rs2) {
  return EncR(0x00, rs2, rs1, 0x4, rd, 0x33);
}
inline uint32_t EncOr(uint8_t rd, uint8_t rs1, uint8_t rs2) {
  return EncR(0x00, rs2, rs1, 0x6, rd, 0x33);
}
inline uint32_t EncAnd(uint8_t rd, uint8_t rs1, uint8_t rs2) {
  return EncR(0x00, rs2, rs1, 0x7, rd, 0x33);
}
inline uint32_t EncAddw(uint8_t rd, uint8_t rs1, uint8_t rs2) {
  return EncR(0x00, rs2, rs1, 0x0, rd, 0x3B);
}
inline uint32_t EncLui(uint8_t rd, uint32_t imm20) {
  return EncU(imm20, rd, 0x37);
}
inline uint32_t EncAuipc(uint8_t rd, uint32_t imm20) {
  return EncU(imm20, rd, 0x17);
}
inline uint32_t EncJal(uint8_t rd, int32_t offset) {
  return EncJ(offset, rd, 0x6F);
}
inline uint32_t EncJalr(uint8_t rd, uint8_t rs1, int32_t imm) {
  return EncI(imm, rs1, 0x0, rd, 0x67);
}
inline uint32_t EncBeq(uint8_t rs1, uint8_t rs2, int32_t offset) {
  return EncB(offset, rs2, rs1, 0x0, 0x63);
}
inline uint32_t EncBne(uint8_t rs1, uint8_t rs2, int32_t offset) {
  return EncB(offset, rs2, rs1, 0x1, 0x63);
}
inline uint32_t EncBlt(uint8_t rs1, uint8_t rs2, int32_t offset) {
  return EncB(offset, rs2, rs1, 0x4, 0x63);
}
inline uint32_t EncBge(uint8_t rs1, uint8_t rs2, int32_t offset) {
  return EncB(offset, rs2, rs1, 0x5, 0x63);
}
inline uint32_t EncLb(uint8_t rd, uint8_t rs1, int32_t imm) {
  return EncI(imm, rs1, 0x0, rd, 0x03);
}
inline uint32_t EncLh(uint8_t rd, uint8_t rs1, int32_t imm) {
  return EncI(imm, rs1, 0x1, rd, 0x03);
}
inline uint32_t EncLw(uint8_t rd, uint8_t rs1, int32_t imm) {
  return EncI(imm, rs1, 0x2, rd, 0x03);
}
inline uint32_t EncLd(uint8_t rd, uint8_t rs1, int32_t imm) {
  return EncI(imm, rs1, 0x3, rd, 0x03);
}
inline uint32_t EncLbu(uint8_t rd, uint8_t rs1, int32_t imm) {
  return EncI(imm, rs1, 0x4, rd, 0x03);
}
inline uint32_t EncLhu(uint8_t rd, uint8_t rs1, int32_t imm) {
  return EncI(imm, rs1, 0x5, rd, 0x03);
}
inline uint32_t EncLwu(uint8_t rd, uint8_t rs1, int32_t imm) {
  return EncI(imm, rs1, 0x6, rd, 0x03);
}
inline uint32_t EncSb(uint8_t rs2, uint8_t rs1, int32_t imm) {
  return EncS(imm, rs2, rs1, 0x0, 0x23);
}
inline uint32_t EncSh(uint8_t rs2, uint8_t rs1, int32_t imm) {
  return EncS(imm, rs2, rs1, 0x1, 0x23);
}
inline uint32_t EncSw(uint8_t rs2, uint8_t rs1, int32_t imm) {
  return EncS(imm, rs2, rs1, 0x2, 0x23);
}
inline uint32_t EncSd(uint8_t rs2, uint8_t rs1, int32_t imm) {
  return EncS(imm, rs2, rs1, 0x3, 0x23);
}
inline uint32_t EncCsrrw(uint8_t rd, uint16_t csr, uint8_t rs1) {
  return EncI(int32_t(csr & 0xFFF), rs1, 0x1, rd, 0x73);
}
inline uint32_t EncCsrrs(uint8_t rd, uint16_t csr, uint8_t rs1) {
  return EncI(int32_t(csr & 0xFFF), rs1, 0x2, rd, 0x73);
}
inline uint32_t EncCsrrc(uint8_t rd, uint16_t csr, uint8_t rs1) {
  return EncI(int32_t(csr & 0xFFF), rs1, 0x3, rd, 0x73);
}
inline uint32_t EncEcall() { return 0x00000073U; }
inline uint32_t EncEbreak() { return 0x00100073U; }
inline uint32_t EncMret() { return 0x30200073U; }
inline uint32_t EncIllegal32() { return 0xFFFFFFFFU; }

// ============================================================================
// Retirement Event Structure & Independent Reference Oracle
// ============================================================================

struct CalibEvent {
  uint32_t hart_id    = 0;
  uint64_t seq        = 0;
  bool     trap       = false;
  uint64_t pc         = 0;
  uint64_t next_pc    = 0;
  uint32_t insn       = 0;
  bool     has_rd     = false;
  uint8_t  rd         = 0;
  uint64_t rd_val     = 0;
  uint64_t cause      = 0;
  uint64_t tval       = 0;
  uint64_t epc        = 0;
  bool     is_store   = false;
  uint64_t store_addr = 0;
  uint64_t store_data = 0;
  uint8_t  store_size = 0;
};

class CalibRefOracle {
 public:
  uint64_t pc = kResetVector;
  uint64_t regs[32] = {0};
  uint64_t mstatus  = kMstatusReset;
  uint64_t mie      = 0;
  uint64_t mtvec    = 0;
  uint64_t mscratch = 0;
  uint64_t mepc     = 0;
  uint64_t mcause   = 0;
  uint64_t mtval    = 0;
  uint64_t mip      = 0;
  uint64_t seq      = 0;

  bool     tohost_written = false;
  uint64_t tohost_value   = 0;
  uint32_t mmio_rd_ctr    = 0;
  uint32_t mmio_wr_ctr    = 0;

  std::map<uint64_t, uint8_t> mem;
  std::vector<CalibEvent> events;

  void Reset(uint64_t start_pc = kResetVector) {
    pc = start_pc;
    for (int i = 0; i < 32; ++i) regs[i] = 0;
    mstatus = kMstatusReset;
    mie = 0;
    mtvec = 0;
    mscratch = 0;
    mepc = 0;
    mcause = 0;
    mtval = 0;
    mip = 0;
    seq = 0;
    tohost_written = false;
    tohost_value = 0;
    mmio_rd_ctr = 0;
    mmio_wr_ctr = 0;
    mem.clear();
    events.clear();
  }

  void WriteWord32(uint64_t addr, uint32_t w) {
    for (int b = 0; b < 4; ++b) {
      mem[addr + uint64_t(b)] = uint8_t((w >> (b * 8)) & 0xFFU);
    }
  }

  void WriteWord64(uint64_t addr, uint64_t dw) {
    for (int b = 0; b < 8; ++b) {
      mem[addr + uint64_t(b)] = uint8_t((dw >> (b * 8)) & 0xFFULL);
    }
  }

  uint64_t ReadBytes(uint64_t addr, int nbytes) const {
    uint64_t v = 0;
    for (int b = 0; b < nbytes; ++b) {
      auto it = mem.find(addr + uint64_t(b));
      uint8_t byte_val = (it != mem.end()) ? it->second : 0;
      v |= (uint64_t(byte_val) << (b * 8));
    }
    return v;
  }

  static int64_t Sext(uint64_t val, int bits) {
    uint64_t shift = uint64_t(64 - bits);
    return int64_t(val << shift) >> shift;
  }

  static uint64_t MstatusOnTrap(uint64_t s) {
    uint64_t mie_bit = (s & kMstatusMie) ? 1ULL : 0ULL;
    uint64_t mpie_bit = (s & kMstatusMpie) ? 1ULL : 0ULL;
    return ((s & ~kMstatusWmask) |
            (mie_bit ? kMstatusMpie : 0ULL) |
            (mpie_bit ? kMstatusMie : 0ULL)) |
           kMstatusMppM;
  }

  static uint64_t MstatusOnMret(uint64_t s) {
    uint64_t mpie_bit = (s & kMstatusMpie) ? 1ULL : 0ULL;
    return ((s & ~kMstatusWmask) |
            (mpie_bit ? kMstatusMie : 0ULL) |
            kMstatusMpie) |
           kMstatusMppM;
  }

  CalibEvent Step() {
    CalibEvent ev{};
    ev.hart_id = 0;
    ev.seq     = seq++;
    ev.pc      = pc;

    if ((pc & 0x3ULL) != 0) {
      ev.trap    = true;
      ev.cause   = 0;
      ev.tval    = pc;
      ev.epc     = pc;
      ev.next_pc = mtvec;
      mepc       = pc;
      mcause     = ev.cause;
      mtval      = ev.tval;
      mstatus    = MstatusOnTrap(mstatus);
      pc         = mtvec;
      events.push_back(ev);
      return ev;
    }

    uint32_t ir = uint32_t(ReadBytes(pc, 4));
    ev.insn = ir;

    uint8_t opcode = uint8_t(ir & 0x7FU);
    uint8_t rd     = uint8_t((ir >> 7) & 0x1FU);
    uint8_t funct3 = uint8_t((ir >> 12) & 0x7U);
    uint8_t rs1    = uint8_t((ir >> 15) & 0x1FU);
    uint8_t rs2    = uint8_t((ir >> 20) & 0x1FU);
    uint8_t funct7 = uint8_t((ir >> 25) & 0x7FU);

    uint64_t v_rs1 = (rs1 == 0) ? 0ULL : regs[rs1];
    uint64_t v_rs2 = (rs2 == 0) ? 0ULL : regs[rs2];

    auto take_trap = [&](uint64_t cause, uint64_t tval) {
      ev.trap    = true;
      ev.has_rd  = false;
      ev.rd      = rd;
      ev.rd_val  = 0;
      ev.cause   = cause;
      ev.tval    = tval;
      ev.epc     = pc;
      ev.next_pc = mtvec;
      mepc       = pc;
      mcause     = cause;
      mtval      = tval;
      mstatus    = MstatusOnTrap(mstatus);
      pc         = mtvec;
      events.push_back(ev);
      return ev;
    };

    if ((ir & 0x3U) != 0x3U) {
      return take_trap(2ULL, uint64_t(ir & 0xFFFFU));
    }

    uint64_t next_pc = pc + 4;
    bool writes_rd = false;
    uint64_t rd_val = 0;

    switch (opcode) {
      case 0x37: {  // LUI
        rd_val = uint64_t(int64_t(int32_t(ir & 0xFFFFF000U)));
        writes_rd = true;
        break;
      }
      case 0x17: {  // AUIPC
        rd_val = pc + uint64_t(int64_t(int32_t(ir & 0xFFFFF000U)));
        writes_rd = true;
        break;
      }
      case 0x6F: {  // JAL
        uint32_t b20    = (ir >> 31) & 1U;
        uint32_t b10_1  = (ir >> 21) & 0x3FFU;
        uint32_t b11    = (ir >> 20) & 1U;
        uint32_t b19_12 = (ir >> 12) & 0xFFU;
        uint64_t raw_off = (uint64_t(b20) << 20) | (uint64_t(b19_12) << 12) |
                           (uint64_t(b11) << 11) | (uint64_t(b10_1) << 1);
        int64_t off = Sext(raw_off, 21);
        rd_val = pc + 4;
        next_pc = pc + uint64_t(off);
        writes_rd = true;
        break;
      }
      case 0x67: {  // JALR
        if (funct3 != 0) return take_trap(2ULL, uint64_t(ir));
        int64_t imm = Sext(ir >> 20, 12);
        rd_val = pc + 4;
        next_pc = (v_rs1 + uint64_t(imm)) & ~1ULL;
        writes_rd = true;
        break;
      }
      case 0x63: {  // BRANCH
        uint32_t b12   = (ir >> 31) & 1U;
        uint32_t b10_5 = (ir >> 25) & 0x3FU;
        uint32_t b4_1  = (ir >> 8) & 0xFU;
        uint32_t b11   = (ir >> 7) & 1U;
        uint64_t raw_off = (uint64_t(b12) << 12) | (uint64_t(b11) << 11) |
                           (uint64_t(b10_5) << 5) | (uint64_t(b4_1) << 1);
        int64_t off = Sext(raw_off, 13);
        bool taken = false;
        switch (funct3) {
          case 0x0: taken = (v_rs1 == v_rs2); break;
          case 0x1: taken = (v_rs1 != v_rs2); break;
          case 0x4: taken = (int64_t(v_rs1) < int64_t(v_rs2)); break;
          case 0x5: taken = (int64_t(v_rs1) >= int64_t(v_rs2)); break;
          case 0x6: taken = (v_rs1 < v_rs2); break;
          case 0x7: taken = (v_rs1 >= v_rs2); break;
          default: return take_trap(2ULL, uint64_t(ir));
        }
        if (taken) next_pc = pc + uint64_t(off);
        break;
      }
      case 0x03: {  // LOAD
        int64_t imm = Sext(ir >> 20, 12);
        uint64_t addr = v_rs1 + uint64_t(imm);
        int nbytes = 0;
        bool sign_ext = false;
        switch (funct3) {
          case 0x0: nbytes = 1; sign_ext = true; break;
          case 0x1: nbytes = 2; sign_ext = true; break;
          case 0x2: nbytes = 4; sign_ext = true; break;
          case 0x3: nbytes = 8; sign_ext = false; break;
          case 0x4: nbytes = 1; sign_ext = false; break;
          case 0x5: nbytes = 2; sign_ext = false; break;
          case 0x6: nbytes = 4; sign_ext = false; break;
          default: return take_trap(2ULL, uint64_t(ir));
        }
        if ((addr & uint64_t(nbytes - 1)) != 0) {
          return take_trap(4ULL, addr);
        }
        if (addr == kMmioSeAddr) {
          mmio_rd_ctr += 1;
          rd_val = 0xCAFE000000000000ULL | uint64_t(mmio_rd_ctr);
        } else {
          uint64_t raw = ReadBytes(addr, nbytes);
          rd_val = sign_ext ? uint64_t(Sext(raw, nbytes * 8)) : raw;
        }
        writes_rd = true;
        break;
      }
      case 0x23: {  // STORE
        uint64_t raw_imm = ((uint64_t(ir >> 25) & 0x7FULL) << 5) |
                           (uint64_t(ir >> 7) & 0x1FULL);
        int64_t imm = Sext(raw_imm, 12);
        uint64_t addr = v_rs1 + uint64_t(imm);
        int nbytes = 0;
        uint64_t mask = 0;
        switch (funct3) {
          case 0x0: nbytes = 1; mask = 0xFFULL; break;
          case 0x1: nbytes = 2; mask = 0xFFFFULL; break;
          case 0x2: nbytes = 4; mask = 0xFFFFFFFFULL; break;
          case 0x3: nbytes = 8; mask = 0xFFFFFFFFFFFFFFFFULL; break;
          default: return take_trap(2ULL, uint64_t(ir));
        }
        if ((addr & uint64_t(nbytes - 1)) != 0) {
          return take_trap(6ULL, addr);
        }
        uint64_t st_data = v_rs2 & mask;
        for (int b = 0; b < nbytes; ++b) {
          mem[addr + uint64_t(b)] = uint8_t((st_data >> (b * 8)) & 0xFFULL);
        }
        if (addr == kMmioSeAddr) {
          mmio_wr_ctr += 1;
        }
        if (addr == kTohostAddr && st_data != 0) {
          tohost_written = true;
          tohost_value   = st_data;
        }
        ev.is_store   = true;
        ev.store_addr = addr;
        ev.store_data = st_data;
        ev.store_size = uint8_t(nbytes);
        break;
      }
      case 0x13: {  // OP-IMM
        int64_t imm = Sext(ir >> 20, 12);
        uint8_t shamt = uint8_t((ir >> 20) & 0x3FU);
        switch (funct3) {
          case 0x0: rd_val = v_rs1 + uint64_t(imm); break;
          case 0x2: rd_val = (int64_t(v_rs1) < imm) ? 1ULL : 0ULL; break;
          case 0x3: rd_val = (v_rs1 < uint64_t(imm)) ? 1ULL : 0ULL; break;
          case 0x4: rd_val = v_rs1 ^ uint64_t(imm); break;
          case 0x6: rd_val = v_rs1 | uint64_t(imm); break;
          case 0x7: rd_val = v_rs1 & uint64_t(imm); break;
          case 0x1:
            if ((ir >> 26) != 0) return take_trap(2ULL, uint64_t(ir));
            rd_val = v_rs1 << shamt;
            break;
          case 0x5:
            if ((ir >> 26) == 0) {
              rd_val = v_rs1 >> shamt;
            } else if ((ir >> 26) == 0x10) {
              rd_val = uint64_t(int64_t(v_rs1) >> shamt);
            } else {
              return take_trap(2ULL, uint64_t(ir));
            }
            break;
          default: return take_trap(2ULL, uint64_t(ir));
        }
        writes_rd = true;
        break;
      }
      case 0x1B: {  // OP-IMM-32
        int64_t imm = Sext(ir >> 20, 12);
        if (funct3 == 0x0) {
          uint32_t sum32 = uint32_t(v_rs1) + uint32_t(imm);
          rd_val = uint64_t(int64_t(int32_t(sum32)));
        } else {
          return take_trap(2ULL, uint64_t(ir));
        }
        writes_rd = true;
        break;
      }
      case 0x33: {  // OP
        switch (funct3) {
          case 0x0:
            if (funct7 == 0x00) rd_val = v_rs1 + v_rs2;
            else if (funct7 == 0x20) rd_val = v_rs1 - v_rs2;
            else return take_trap(2ULL, uint64_t(ir));
            break;
          case 0x1: rd_val = v_rs1 << (v_rs2 & 0x3FU); break;
          case 0x2: rd_val = (int64_t(v_rs1) < int64_t(v_rs2)) ? 1ULL : 0ULL; break;
          case 0x3: rd_val = (v_rs1 < v_rs2) ? 1ULL : 0ULL; break;
          case 0x4: rd_val = v_rs1 ^ v_rs2; break;
          case 0x5:
            if (funct7 == 0x00) rd_val = v_rs1 >> (v_rs2 & 0x3FU);
            else if (funct7 == 0x20) rd_val = uint64_t(int64_t(v_rs1) >> (v_rs2 & 0x3FU));
            else return take_trap(2ULL, uint64_t(ir));
            break;
          case 0x6: rd_val = v_rs1 | v_rs2; break;
          case 0x7: rd_val = v_rs1 & v_rs2; break;
          default: return take_trap(2ULL, uint64_t(ir));
        }
        writes_rd = true;
        break;
      }
      case 0x3B: {  // OP-32
        if (funct3 == 0x0 && funct7 == 0x00) {
          uint32_t sum32 = uint32_t(v_rs1) + uint32_t(v_rs2);
          rd_val = uint64_t(int64_t(int32_t(sum32)));
        } else if (funct3 == 0x0 && funct7 == 0x20) {
          uint32_t diff32 = uint32_t(v_rs1) - uint32_t(v_rs2);
          rd_val = uint64_t(int64_t(int32_t(diff32)));
        } else {
          return take_trap(2ULL, uint64_t(ir));
        }
        writes_rd = true;
        break;
      }
      case 0x73: {  // SYSTEM
        uint16_t csr_addr = uint16_t((ir >> 20) & 0xFFFU);
        if (funct3 == 0x0) {
          if (ir == 0x00000073U) {
            return take_trap(11ULL, 0ULL);
          } else if (ir == 0x00100073U) {
            return take_trap(3ULL, pc);
          } else if (ir == 0x30200073U) {
            next_pc = mepc;
            mstatus = MstatusOnMret(mstatus);
          } else {
            return take_trap(2ULL, uint64_t(ir));
          }
        } else {
          uint64_t old_val = 0;
          switch (csr_addr) {
            case kCsrMstatus:  old_val = mstatus; break;
            case kCsrMie:      old_val = mie; break;
            case kCsrMtvec:    old_val = mtvec; break;
            case kCsrMscratch: old_val = mscratch; break;
            case kCsrMepc:     old_val = mepc; break;
            case kCsrMcause:   old_val = mcause; break;
            case kCsrMtval:    old_val = mtval; break;
            case kCsrMip:      old_val = mip; break;
            default: return take_trap(2ULL, uint64_t(ir));
          }
          uint64_t op_val = (funct3 & 0x4U) ? uint64_t(rs1) : v_rs1;
          uint64_t new_val = old_val;
          bool do_write = false;
          switch (funct3 & 0x3U) {
            case 0x1: new_val = op_val; do_write = true; break;
            case 0x2: new_val = old_val | op_val; do_write = (op_val != 0); break;
            case 0x3: new_val = old_val & ~op_val; do_write = (op_val != 0); break;
            default: return take_trap(2ULL, uint64_t(ir));
          }
          if (do_write) {
            switch (csr_addr) {
              case kCsrMstatus:
                mstatus = ((mstatus & ~kMstatusWmask) | (new_val & kMstatusWmask)) | kMstatusMppM;
                break;
              case kCsrMie:      mie = new_val; break;
              case kCsrMtvec:    mtvec = new_val & ~3ULL; break;
              case kCsrMscratch: mscratch = new_val; break;
              case kCsrMepc:     mepc = new_val & ~3ULL; break;
              case kCsrMcause:   mcause = new_val; break;
              case kCsrMtval:    mtval = new_val; break;
              case kCsrMip:      mip = new_val; break;
              default: break;
            }
          }
          rd_val = old_val;
          writes_rd = true;
        }
        break;
      }
      default:
        return take_trap(2ULL, uint64_t(ir));
    }

    ev.trap    = false;
    ev.next_pc = next_pc;
    ev.rd      = rd;
    ev.has_rd  = writes_rd && (rd != 0);
    ev.rd_val  = (writes_rd && (rd != 0)) ? rd_val : 0ULL;

    if (ev.has_rd) {
      regs[rd] = rd_val;
    }
    regs[0] = 0ULL;
    pc = next_pc;
    events.push_back(ev);
    return ev;
  }
};

// ============================================================================
// DUT Clocking, Reset, Program Loader & Event Capture
// ============================================================================

inline void ClearInputs(Vmosaic_calibration_tb* dut) {
  dut->core_rst_i           = 0;
  dut->h_clear_mem_i        = 0;
  dut->h_img_we_i           = 0;
  dut->h_img_addr_i         = 0;
  dut->h_img_data_i         = 0;
  dut->h_rb_req_i           = 0;
  dut->h_rb_addr_i          = 0;
  dut->h_dbg_csr_addr_i     = 0;

  dut->alu_a_i              = 0;
  dut->alu_b_i              = 0;
  dut->alu_op_i             = 0;
  dut->dec_insn_raw_i       = 0x00000013U;
  dut->dec_insn16_i         = 0;
  dut->bt_pc_i              = 0;
  dut->bt_insn_len_i        = 4;
  dut->bt_rs1_val_i         = 0;
  dut->bt_rs2_val_i         = 0;

  dut->csr_addr_i           = 0;
  dut->csr_we_i             = 0;
  dut->csr_op_i             = 0;
  dut->csr_wdata_i          = 0;
  dut->csr_trap_valid_i     = 0;
  dut->csr_trap_cause_i     = 0;
  dut->csr_trap_tval_i      = 0;
  dut->csr_trap_epc_i       = 0;
  dut->csr_mret_valid_i     = 0;
  dut->irq_soft_i           = 0;
  dut->irq_timer_i          = 0;
  dut->irq_ext_i            = 0;
  dut->irq_can_trap_i       = 0;

  dut->ret_rob_valid_0_i    = 0;
  dut->ret_rob_valid_1_i    = 0;
  dut->ret_rob_ready_0_i    = 0;
  dut->ret_rob_ready_1_i    = 0;
  dut->ret_rob_exc_0_i      = 0;
  dut->ret_rob_exc_1_i      = 0;
  dut->ret_rob_ack_0_i      = 0;
  dut->ret_rob_ack_1_i      = 0;
  dut->ret_rob_pc_0_i       = 0;
  dut->ret_rob_pc_1_i       = 0;
  dut->ret_rob_len_0_i      = 4;
  dut->ret_rob_len_1_i      = 4;
  dut->ret_rob_insn_0_i     = 0;
  dut->ret_rob_insn_1_i     = 0;
  dut->ret_pay_valid_0_i    = 0;
  dut->ret_pay_valid_1_i    = 0;
  dut->ret_pay_reg_we_0_i   = 0;
  dut->ret_pay_reg_we_1_i   = 0;
  dut->ret_pay_rd_0_i       = 0;
  dut->ret_pay_rd_1_i       = 0;
  dut->ret_pay_value_0_i    = 0;
  dut->ret_pay_value_1_i    = 0;
  dut->ret_pay_exc_cause_0_i = 0;
  dut->ret_pay_exc_tval_0_i  = 0;

  dut->sq_alloc_valid_i     = 0;
  dut->sq_alloc_id_i        = 0;
  dut->sq_alloc_base_i      = 0;
  dut->sq_alloc_imm_i       = 0;
  dut->sq_alloc_size_i      = 0;
  dut->sq_alloc_addr_valid_i = 0;
  dut->sq_alloc_data_i      = 0;
  dut->sq_alloc_data_valid_i = 0;
  dut->sq_commit_valid_0_i  = 0;
  dut->sq_commit_id_0_i     = 0;

  dut->lsu_direct_req_valid_i = 0;
  dut->lsu_direct_is_store_i  = 0;
  dut->lsu_direct_size_i      = 0;
  dut->lsu_direct_unsigned_i  = 0;
  dut->lsu_direct_base_i      = 0;
  dut->lsu_direct_imm_i       = 0;
  dut->lsu_direct_wdata_i     = 0;
  dut->lsu_direct_dev_i       = 0;
  dut->lsu_mem_req_ready_i    = 1;
  dut->lsu_mem_rsp_valid_i    = 0;
  dut->lsu_mem_rsp_rdata_i    = 0;
  dut->lsu_mem_rsp_fault_i    = 0;

  dut->fpu_req_valid_i      = 0;
  dut->fpu_req_op_i         = 0;
  dut->fpu_req_fmt_i        = 0;
  dut->fpu_req_rm_i         = 0;
  dut->fpu_req_a_i          = 0;
  dut->fpu_req_b_i          = 0;
  dut->fpu_req_c_i          = 0;
  dut->fpu_clear_fcsr_i     = 0;

  dut->vec_cfg_vtype_i      = 0;
  dut->vec_cfg_vl_i         = 0;
  dut->vec_cfg_vstart_i     = 0;
  dut->vec_cfg_vxrm_i       = 0;
  dut->vrf_host_owner_i     = 0;
  dut->vrf_host_rd_valid_i  = 0;
  dut->vrf_host_rd_base_i   = 0;
  dut->vrf_host_rd_elem_i   = 0;
  dut->vrf_host_rd_sew_i    = 0;
  dut->vrf_host_rd_lmul_i   = 0;
  dut->vrf_host_wr_valid_i  = 0;
  dut->vrf_host_wr_base_i   = 0;
  dut->vrf_host_wr_elem_i   = 0;
  dut->vrf_host_wr_sew_i    = 0;
  dut->vrf_host_wr_lmul_i   = 0;
  dut->vrf_host_wr_data_i   = 0;

  dut->valu_exec_valid_i    = 0;
  dut->valu_family_i        = 0;
  dut->valu_op_i            = 0;
  dut->valu_form_i          = 0;
  dut->valu_vd_i            = 0;
  dut->valu_vs1_i           = 0;
  dut->valu_vs2_i           = 0;
  dut->valu_scalar_i        = 0;
  dut->valu_mask_en_i       = 0;

  dut->vlsu_exec_valid_i    = 0;
  dut->vlsu_mode_i          = 0;
  dut->vlsu_we_i            = 0;
  dut->vlsu_fof_i           = 0;
  dut->vlsu_vd_i            = 0;
  dut->vlsu_data_i          = 0;
  dut->vlsu_eew_i           = 0;
  dut->vlsu_base_i          = 0;
  dut->vlsu_stride_i        = 0;
  dut->vlsu_mask_en_i       = 0;
  dut->vdesc_release_i      = 0;
  dut->vlsu_mem_req_ready_i = 1;
  dut->vlsu_mem_rsp_valid_i = 0;
  dut->vlsu_mem_rsp_elem_i  = 0;
  dut->vlsu_mem_rsp_fault_i = 0;
  dut->vlsu_mem_rsp_fault_code_i = 0;
  dut->vlsu_mem_rsp_rdata_i = 0;
}

inline void Tick(Vmosaic_calibration_tb* dut, uint64_t* cycle) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  if (cycle != nullptr) ++(*cycle);
}

inline void ResetAll(Vmosaic_calibration_tb* dut, uint64_t* cycle) {
  ClearInputs(dut);
  dut->rst           = 1;
  dut->core_rst_i    = 1;
  dut->h_clear_mem_i = 1;
  for (int i = 0; i < 4; ++i) {
    Tick(dut, cycle);
  }
  dut->rst           = 0;
  dut->core_rst_i    = 0;
  dut->h_clear_mem_i = 0;
  dut->eval();
}

inline void LoadProgramAndRun(
    Vmosaic_calibration_tb* dut, uint64_t* cycle,
    const std::vector<std::pair<uint64_t, uint32_t>>& insns,
    const std::vector<std::pair<uint64_t, uint64_t>>& data64,
    CalibRefOracle* ref, std::vector<CalibEvent>* dut_events,
    int max_cycles = 400) {
  dut->core_rst_i    = 1;
  dut->h_clear_mem_i = 1;
  Tick(dut, cycle);
  dut->h_clear_mem_i = 0;

  if (ref != nullptr) {
    ref->Reset(kResetVector);
  }

  // Group 32-bit instructions into 64-bit aligned words for h_img_we_i
  std::map<uint64_t, uint64_t> words64;
  for (const auto& kv : insns) {
    uint64_t addr = kv.first;
    uint32_t insn = kv.second;
    uint64_t aligned = addr & ~7ULL;
    if ((addr & 4ULL) != 0) {
      words64[aligned] = (words64[aligned] & 0x00000000FFFFFFFFULL) |
                         (uint64_t(insn) << 32);
    } else {
      words64[aligned] = (words64[aligned] & 0xFFFFFFFF00000000ULL) |
                         uint64_t(insn);
    }
    if (ref != nullptr) {
      ref->WriteWord32(addr, insn);
    }
  }
  for (const auto& kv : data64) {
    words64[kv.first & ~7ULL] = kv.second;
    if (ref != nullptr) {
      ref->WriteWord64(kv.first & ~7ULL, kv.second);
    }
  }

  for (const auto& kv : words64) {
    dut->h_img_we_i   = 1;
    dut->h_img_addr_i = kv.first;
    dut->h_img_data_i = kv.second;
    Tick(dut, cycle);
  }
  dut->h_img_we_i   = 0;
  dut->h_img_addr_i = 0;
  dut->h_img_data_i = 0;

  dut->core_rst_i = 0;
  dut->eval();

  if (dut_events != nullptr) {
    dut_events->clear();
  }

  for (int c = 0; c < max_cycles; ++c) {
    Tick(dut, cycle);
    if (dut->c_evt_valid_o && dut_events != nullptr) {
      CalibEvent ev{};
      ev.hart_id    = dut->c_evt_hart_id_o;
      ev.seq        = dut->c_evt_seq_o;
      ev.trap       = dut->c_evt_trap_o != 0;
      ev.pc         = dut->c_evt_pc_o;
      ev.next_pc    = dut->c_evt_next_pc_o;
      ev.insn       = dut->c_evt_insn_o;
      ev.has_rd     = dut->c_evt_has_rd_o != 0;
      ev.rd         = uint8_t(dut->c_evt_rd_o & 0x1FU);
      ev.rd_val     = dut->c_evt_rd_value_o;
      ev.cause      = dut->c_evt_cause_o;
      ev.tval       = dut->c_evt_tval_o;
      ev.epc        = dut->c_evt_epc_o;
      ev.is_store   = dut->c_evt_is_store_o != 0;
      ev.store_addr = dut->c_evt_store_addr_o;
      ev.store_data = dut->c_evt_store_data_o;
      ev.store_size = uint8_t(dut->c_evt_store_size_o & 0xFU);
      dut_events->push_back(ev);
    }
    if (dut->tohost_written_o) {
      // Run two extra cycles so the final tohost store commits and any pending
      // duplicate event (N21) can flush.
      for (int extra = 0; extra < 2; ++extra) {
        Tick(dut, cycle);
        if (dut->c_evt_valid_o && dut_events != nullptr) {
          CalibEvent ev{};
          ev.hart_id    = dut->c_evt_hart_id_o;
          ev.seq        = dut->c_evt_seq_o;
          ev.trap       = dut->c_evt_trap_o != 0;
          ev.pc         = dut->c_evt_pc_o;
          ev.next_pc    = dut->c_evt_next_pc_o;
          ev.insn       = dut->c_evt_insn_o;
          ev.has_rd     = dut->c_evt_has_rd_o != 0;
          ev.rd         = uint8_t(dut->c_evt_rd_o & 0x1FU);
          ev.rd_val     = dut->c_evt_rd_value_o;
          ev.cause      = dut->c_evt_cause_o;
          ev.tval       = dut->c_evt_tval_o;
          ev.epc        = dut->c_evt_epc_o;
          ev.is_store   = dut->c_evt_is_store_o != 0;
          ev.store_addr = dut->c_evt_store_addr_o;
          ev.store_data = dut->c_evt_store_data_o;
          ev.store_size = uint8_t(dut->c_evt_store_size_o & 0xFU);
          dut_events->push_back(ev);
        }
      }
      break;
    }
  }

  if (ref != nullptr) {
    for (int s = 0; s < max_cycles && !ref->tohost_written; ++s) {
      ref->Step();
    }
  }
}

inline uint64_t ReadbackRamWord(Vmosaic_calibration_tb* dut, uint64_t addr) {
  dut->h_rb_req_i  = 1;
  dut->h_rb_addr_i = addr;
  dut->eval();
  uint64_t val = dut->h_rb_data_o;
  dut->h_rb_req_i = 0;
  dut->eval();
  return val;
}

}  // namespace mosaic_calib

#endif  // MOSAIC_SIM_COMMON_CALIBRATION_COMMON_H_
