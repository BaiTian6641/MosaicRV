// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Wave 14A-3 Live Verilator End-to-End Verification & Benchmark
// for Chimera v2 Native Micro-Op Emitter (`mosaic_chimera_emitter`).
//
// Exercises:
//   * Default RVA23 (`mode_key == 0`) zero-overhead native bypass
//   * Dynamic R01 pack load into 4x 1RW template SRAMs (zero hardcoded opcodes)
//   * Hot Wasm-style integer loop with Stack-RAT folding (<0.6 uops/Wasm-op),
//     Zbb (`clzw`/`rolw`), Zicond (`select` 3-uop AtomicMacro in 1 cycle)
//   * Scalar IEEE-754 FP + Zfa (`fadd`, `fmul`, `fminm`, `fround`, `fcvtmod`)
//   * SIMD128 (`v128` -> RVV 1.0 `vadd`/`vmul` + 16B bounds-checked load/store)
//   * Threads Atomic (`Zacas` `amocas.w` + `Zalasr` `aq/rl` + `Ztso`)
//   * Zero-cycle 66-bit Linear-Memory Sandbox OOB traps (incl. 32b/64b wrap)
//   * I04-I06 AtomicMacro store-before-macro_last rejection
//   * O(1) 1-cycle Stack-RAT checkpoint & exception rollback + OVF/UNF traps
//   * Peak 4 native RVA23 uops/cycle sustained emission burst

#include <verilated.h>

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "Vmosaic_chimera_emitter.h"

namespace {

constexpr uint32_t EMIT_W = 4;

// Native RVA23 uop classes (matching mosaic_chimera_emitter)
constexpr uint8_t UOP_ALU    = 0;
constexpr uint8_t UOP_MULDIV = 2;
constexpr uint8_t UOP_LOAD   = 3;
constexpr uint8_t UOP_STORE  = 4;
constexpr uint8_t UOP_FP     = 6;
constexpr uint8_t UOP_VEC    = 7;

// Register domains
constexpr uint8_t DOM_INT = 0;
constexpr uint8_t DOM_FP  = 1;
constexpr uint8_t DOM_VEC = 2;

// Generic R01 template kinds
constexpr uint8_t TPL_NOP          = 0;
constexpr uint8_t TPL_PUSH_LOCAL   = 1;
constexpr uint8_t TPL_POP_LOCAL    = 2;
constexpr uint8_t TPL_TEE_LOCAL    = 3;
constexpr uint8_t TPL_PUSH_IMM     = 4;
constexpr uint8_t TPL_STACK_OP     = 5;
constexpr uint8_t TPL_ALU          = 6;
constexpr uint8_t TPL_MULDIV       = 7;
constexpr uint8_t TPL_FP           = 8;
constexpr uint8_t TPL_VEC          = 9;
constexpr uint8_t TPL_LINMEM_LOAD  = 10;
constexpr uint8_t TPL_LINMEM_STORE = 11;
constexpr uint8_t TPL_LINMEM_AMO   = 12;
constexpr uint8_t TPL_BRANCH       = 13;
constexpr uint8_t TPL_REG_DIRECT   = 14;

// Stack subops
constexpr uint8_t STK_DROP   = 0;
constexpr uint8_t STK_DUP    = 1;
constexpr uint8_t STK_SWAP   = 2;
constexpr uint8_t STK_SELECT = 3;

// Native RVA23 opcodes (mosaic_pkg)
constexpr uint8_t ALU_ADD       = 0;
constexpr uint8_t ALU_SUB       = 1;
constexpr uint8_t ALU_SLT       = 3;
constexpr uint8_t ALU_XOR       = 5;
constexpr uint8_t ALU_OR        = 8;
constexpr uint8_t ALU_ADDW      = 10;
constexpr uint8_t ALU_SUBW      = 11;
constexpr uint8_t ALU_CZERO_EQZ = 16;
constexpr uint8_t ALU_CZERO_NEZ = 17;
constexpr uint8_t ALU_ROLW      = 50;
constexpr uint8_t ALU_CLZW      = 53;

constexpr uint8_t MD_MUL        = 0;

constexpr uint8_t FP_ADD        = 0;
constexpr uint8_t FP_MUL        = 2;
constexpr uint8_t FP_MINM       = 27;  // Zfa
constexpr uint8_t FP_ROUND      = 29;  // Zfa
constexpr uint8_t FP_CVTMOD     = 31;  // Zfa

constexpr uint8_t AMO_OP_ADD    = 0;
constexpr uint8_t AMO_OP_CAS    = 9;   // Zacas

constexpr uint8_t VEC_OP_VADD   = 1;
constexpr uint8_t VEC_OP_VMUL   = 5;

constexpr uint8_t MSZ_4B  = 2;
constexpr uint8_t MSZ_8B  = 3;
constexpr uint8_t MSZ_16B = 4;

// Fault codes
constexpr uint8_t FAULT_STACK_UNDERFLOW   = 21;
constexpr uint8_t FAULT_STACK_OVERFLOW    = 22;
constexpr uint8_t FAULT_ATOMIC_MACRO_VIOL = 23;
constexpr uint8_t FAULT_LINMEM_OOB        = 24;

// Pack-assigned dynamic template IDs (loaded into 1RW SRAM at runtime — strict R01)
enum DynTplId : uint8_t {
  TID_NOP           = 1,
  TID_GET_LOCAL_I   = 2,
  TID_SET_LOCAL_I   = 3,
  TID_TEE_LOCAL_I   = 4,
  TID_CONST_I32     = 5,
  TID_I32_ADD       = 6,
  TID_I32_SUB       = 7,
  TID_I32_XOR       = 8,
  TID_I32_MUL       = 9,
  TID_I32_CLZ       = 10,  // Zbb
  TID_I32_ROTL      = 11,  // Zbb
  TID_I32_LT_S      = 12,
  TID_SELECT        = 13,  // Zicond
  TID_BR_IF         = 14,
  TID_DROP          = 15,
  TID_DUP           = 16,
  TID_SWAP          = 17,
  TID_I32_LOAD      = 18,
  TID_I32_STORE     = 19,
  TID_GET_LOCAL_F   = 20,
  TID_SET_LOCAL_F   = 21,
  TID_F64_ADD       = 22,
  TID_F64_MUL       = 23,
  TID_F64_MIN       = 24,  // Zfa FP_MINM
  TID_F64_NEAREST   = 25,  // Zfa FP_ROUND
  TID_I32_TRUNC_MOD = 26,  // Zfa FP_CVTMOD
  TID_GET_LOCAL_V   = 27,
  TID_SET_LOCAL_V   = 28,
  TID_V128_LOAD     = 29,  // RVV 16B
  TID_V128_STORE    = 30,  // RVV 16B
  TID_I32X4_ADD     = 31,  // RVV v128
  TID_I32X4_MUL     = 32,  // RVV v128
  TID_I32_CAS       = 33,  // Zacas + Ztso
  TID_I32_AMO_ADD   = 34,  // RV64A + Ztso
  TID_BAD_CONT_ST   = 35,  // Negative test: store with macro_cont=1 (I04-I06 violation)
  TID_REG_DIRECT    = 36,  // Direct reg-to-reg ALU uop (for 4-wide burst check)
  TID_I64_LOAD      = 37,
};

uint64_t PackTpl(uint8_t kind, uint8_t dom, uint8_t pop_cnt, bool push_en,
                 bool macro_cont, bool use_imm, bool wr_aux6, bool rd_aux6,
                 bool is_ext_alu, bool flag0, bool flag1, uint8_t native_op,
                 uint8_t aux_ctrl, bool ztso_force = false, bool is_mmio = false,
                 uint32_t imm32 = 0) {
  uint64_t w = 0;
  w |= static_cast<uint64_t>(kind & 0xF);
  w |= static_cast<uint64_t>(dom & 0x3) << 4;
  w |= static_cast<uint64_t>(pop_cnt & 0x3) << 6;
  w |= static_cast<uint64_t>(push_en ? 1 : 0) << 8;
  w |= static_cast<uint64_t>(macro_cont ? 1 : 0) << 9;
  w |= static_cast<uint64_t>(use_imm ? 1 : 0) << 10;
  w |= static_cast<uint64_t>(wr_aux6 ? 1 : 0) << 11;
  w |= static_cast<uint64_t>(rd_aux6 ? 1 : 0) << 12;
  w |= static_cast<uint64_t>(is_ext_alu ? 1 : 0) << 13;
  w |= static_cast<uint64_t>(flag0 ? 1 : 0) << 14;
  w |= static_cast<uint64_t>(flag1 ? 1 : 0) << 15;
  w |= static_cast<uint64_t>(native_op & 0x3F) << 16;
  w |= static_cast<uint64_t>(aux_ctrl & 0x7) << 22;
  w |= static_cast<uint64_t>(ztso_force ? 1 : 0) << 25;
  w |= static_cast<uint64_t>(is_mmio ? 1 : 0) << 26;
  w |= static_cast<uint64_t>(imm32) << 32;
  return w;
}

struct GuestOp {
  uint8_t  tpl_id = 0;
  uint64_t pc     = 0;
  uint8_t  len    = 1;
  uint64_t f0     = 0;
  uint64_t f1     = 0;
};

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
  bool     is_amo      = false;
  bool     amo_aq      = false;
  bool     amo_rl      = false;
  bool     ztso        = false;
  bool     is_mmio     = false;
  bool     is_linmem   = false;
  bool     bounds_ok   = false;
  bool     macro_first = false;
  bool     macro_last  = false;
  bool     store_auth  = false;
};

// Helper to extract bit-fields from Verilator wide vectors (VlWide<N>)
template <size_t N>
uint64_t GetBits64(const VlWide<N>& w, uint32_t bit_lsb, uint32_t width) {
  uint64_t res = 0;
  for (uint32_t i = 0; i < width; ++i) {
    const uint32_t b = bit_lsb + i;
    const uint32_t word_idx = b >> 5;
    const uint32_t bit_idx  = b & 31u;
    if ((w[word_idx] >> bit_idx) & 1u) {
      res |= (1ULL << i);
    }
  }
  return res;
}

template <size_t N>
void SetBits64(VlWide<N>& w, uint32_t bit_lsb, uint32_t width, uint64_t val) {
  for (uint32_t i = 0; i < width; ++i) {
    const uint32_t b = bit_lsb + i;
    const uint32_t word_idx = b >> 5;
    const uint32_t bit_idx  = b & 31u;
    if ((val >> i) & 1ULL) {
      w[word_idx] |= (1u << bit_idx);
    } else {
      w[word_idx] &= ~(1u << bit_idx);
    }
  }
}

uint32_t GetBits32Scalar(uint32_t val, uint32_t bit_lsb, uint32_t width) {
  const uint32_t mask = (width == 32u) ? 0xFFFFFFFFu : ((1u << width) - 1u);
  return (val >> bit_lsb) & mask;
}

// Reference RVA23 architectural execution engine to verify emitted native uops
struct RefRva23Backend {
  static constexpr uint64_t kLinmemBase = 0x80000000ULL;
  static constexpr uint64_t kLinmemSize = 65536ULL;

  std::array<uint64_t, 64> xreg{};
  std::array<uint64_t, 64> freg{};
  std::array<std::array<uint32_t, 4>, 64> vreg{};
  std::vector<uint8_t> linmem;

  RefRva23Backend() : linmem(kLinmemSize, 0) {}

  uint32_t Load32(uint64_t ea) const {
    const uint64_t off = ea - kLinmemBase;
    uint32_t v = 0;
    std::memcpy(&v, &linmem[off], 4);
    return v;
  }

  void Store32(uint64_t ea, uint32_t v) {
    const uint64_t off = ea - kLinmemBase;
    std::memcpy(&linmem[off], &v, 4);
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

  void Exec(const EmittedUop& u) {
    xreg[0] = 0;
    if (u.cls == UOP_ALU) {
      const uint64_t a = xreg[u.rs1];
      const uint64_t b = u.use_imm ? u.imm : xreg[u.rs2];
      uint64_t res = 0;
      switch (u.op) {
        case ALU_ADD:       res = a + b; break;
        case ALU_SUB:       res = a - b; break;
        case ALU_XOR:       res = a ^ b; break;
        case ALU_OR:        res = a | b; break;
        case ALU_SLT:       res = (static_cast<int64_t>(a) < static_cast<int64_t>(b)) ? 1ULL : 0ULL; break;
        case ALU_ADDW:      res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(static_cast<uint32_t>(a) + static_cast<uint32_t>(b)))); break;
        case ALU_SUBW:      res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(static_cast<uint32_t>(a) - static_cast<uint32_t>(b)))); break;
        case ALU_CZERO_EQZ: res = (b == 0) ? 0ULL : a; break;
        case ALU_CZERO_NEZ: res = (b != 0) ? 0ULL : a; break;
        case ALU_CLZW:      res = Clz32(static_cast<uint32_t>(a)); break;
        case ALU_ROLW:      res = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(Rol32(static_cast<uint32_t>(a), static_cast<uint32_t>(b))))); break;
        case 15 /*PASSB*/:  res = b; break;
        default: break;
      }
      if (u.rd != 0) xreg[u.rd] = res;
    } else if (u.cls == UOP_MULDIV) {
      const uint32_t a = static_cast<uint32_t>(xreg[u.rs1]);
      const uint32_t b = static_cast<uint32_t>(xreg[u.rs2]);
      const int32_t prod = static_cast<int32_t>(a * b);
      if (u.rd != 0) xreg[u.rd] = static_cast<uint64_t>(static_cast<int64_t>(prod));
    } else if (u.cls == UOP_LOAD && !u.is_amo) {
      const uint32_t val = Load32(u.imm);
      if (u.rd != 0) xreg[u.rd] = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(val)));
    } else if (u.cls == UOP_STORE) {
      Store32(u.imm, static_cast<uint32_t>(xreg[u.rs2]));
    } else if (u.is_amo) {
      const uint32_t old_v = Load32(u.imm);
      if (u.op == AMO_OP_CAS) {
        const uint32_t exp_v = static_cast<uint32_t>(xreg[u.rs2]);
        const uint32_t rep_v = static_cast<uint32_t>(xreg[u.rs3]);
        if (old_v == exp_v) {
          Store32(u.imm, rep_v);
        }
      } else if (u.op == AMO_OP_ADD) {
        Store32(u.imm, old_v + static_cast<uint32_t>(xreg[u.rs2]));
      }
      if (u.rd != 0) xreg[u.rd] = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(old_v)));
    } else if (u.cls == UOP_VEC) {
      if (u.is_linmem && !u.store_auth) {
        // 16B v128.load
        for (int lane = 0; lane < 4; ++lane) {
          vreg[u.rd][lane] = Load32(u.imm + static_cast<uint64_t>(lane * 4));
        }
      } else if (u.is_linmem && u.store_auth) {
        // 16B v128.store
        for (int lane = 0; lane < 4; ++lane) {
          Store32(u.imm + static_cast<uint64_t>(lane * 4), vreg[u.rs2][lane]);
        }
      } else if (u.op == VEC_OP_VADD) {
        for (int lane = 0; lane < 4; ++lane) {
          vreg[u.rd][lane] = vreg[u.rs1][lane] + vreg[u.rs2][lane];
        }
      } else if (u.op == VEC_OP_VMUL) {
        for (int lane = 0; lane < 4; ++lane) {
          vreg[u.rd][lane] = vreg[u.rs1][lane] * vreg[u.rs2][lane];
        }
      } else if (u.op == 0) {
        vreg[u.rd] = vreg[u.rs1];
      }
    }
    xreg[0] = 0;
  }
};

class Harness {
 public:
  Vmosaic_chimera_emitter dut;
  int errors = 0;
  uint64_t cycles = 0;
  uint32_t peak_uops_per_cyc = 0;

  void Check(bool cond, const std::string& msg) {
    if (!cond) {
      std::fprintf(stderr, "[FAIL cyc=%llu] %s\n",
                   static_cast<unsigned long long>(cycles), msg.c_str());
      ++errors;
    }
  }

  void ClearInputs() {
    dut.clk_i              = 0;
    dut.rst_n_i            = 1;
    dut.mode_key_i         = 1;
    dut.active_valid_i     = 1;
    dut.chimera_entered_i  = 1;
    dut.ztso_en_i          = 1;
    dut.stack_rat_en_i     = 1;
    dut.linmem_guard_en_i  = 1;
    dut.flush_i            = 0;
    dut.out_ready_i        = 1;
    dut.cfg_clear_all_i    = 0;
    dut.cfg_tpl_we_i       = 0;
    dut.cfg_tpl_idx_i      = 0;
    dut.cfg_tpl_wdata_i    = 0;
    dut.linmem_cfg_we_i    = 0;
    dut.linmem_cfg_en_i    = 0;
    dut.linmem_base_i      = 0;
    dut.linmem_limit_i     = 0;
    dut.ckpt_save_i        = 0;
    dut.ckpt_save_id_i     = 0;
    dut.arch_commit_i      = 0;
    dut.rollback_valid_i   = 0;
    dut.rollback_to_arch_i = 0;
    dut.rollback_ckpt_id_i = 0;
    ClearBundleInputs();
  }

  void ClearBundleInputs() {
    dut.in_valid_i  = 0;
    dut.in_tpl_id_i = 0;
    dut.in_len_i    = 0;
    for (size_t i = 0; i < 8; ++i) {
      dut.in_pc_i[i]     = 0;
      dut.in_field0_i[i] = 0;
      dut.in_field1_i[i] = 0;
    }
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

  void LoadTemplate(uint8_t idx, uint64_t word) {
    dut.cfg_tpl_we_i    = 1;
    dut.cfg_tpl_idx_i   = idx;
    dut.cfg_tpl_wdata_i = word;
    Tick();
    dut.cfg_tpl_we_i = 0;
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

  std::vector<EmittedUop> CollectEmitted() {
    std::vector<EmittedUop> out;
    dut.eval();
    const uint8_t vmask = dut.emit_valid_o;
    uint32_t cnt = 0;
    for (uint32_t k = 0; k < EMIT_W; ++k) {
      if ((vmask >> k) & 1u) {
        ++cnt;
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
        u.use_imm     = ((dut.emit_use_imm_o >> k) & 1u) != 0;
        u.is_amo      = ((dut.emit_is_amo_o >> k) & 1u) != 0;
        u.amo_aq      = ((dut.emit_amo_aq_o >> k) & 1u) != 0;
        u.amo_rl      = ((dut.emit_amo_rl_o >> k) & 1u) != 0;
        u.ztso        = ((dut.emit_ztso_o >> k) & 1u) != 0;
        u.is_mmio     = ((dut.emit_is_mmio_o >> k) & 1u) != 0;
        u.is_linmem   = ((dut.emit_is_linmem_o >> k) & 1u) != 0;
        u.bounds_ok   = ((dut.emit_bounds_ok_o >> k) & 1u) != 0;
        u.macro_first = ((dut.emit_macro_first_o >> k) & 1u) != 0;
        u.macro_last  = ((dut.emit_macro_last_o >> k) & 1u) != 0;
        u.store_auth  = ((dut.emit_store_auth_o >> k) & 1u) != 0;
        out.push_back(u);
      }
    }
    if (cnt > peak_uops_per_cyc) peak_uops_per_cyc = cnt;
    return out;
  }

  // Feed one 1..4 op bundle into Stage 0 (1 cycle) and capture Stage 1 outputs on next cycle
  std::vector<EmittedUop> IssueBundleAndCapture(const std::vector<GuestOp>& ops,
                                                bool* trap_seen = nullptr,
                                                uint8_t* trap_code = nullptr) {
    ClearBundleInputs();
    uint32_t tpl_pack = 0;
    uint32_t len_pack = 0;
    uint8_t  vmask    = 0;
    for (size_t i = 0; i < ops.size() && i < EMIT_W; ++i) {
      vmask |= static_cast<uint8_t>(1u << i);
      tpl_pack |= static_cast<uint32_t>(ops[i].tpl_id) << (i * 8u);
      len_pack |= static_cast<uint32_t>(ops[i].len & 0x1Fu) << (i * 5u);
      SetBits64(dut.in_pc_i, static_cast<uint32_t>(i * 64u), 64u, ops[i].pc);
      SetBits64(dut.in_field0_i, static_cast<uint32_t>(i * 64u), 64u, ops[i].f0);
      SetBits64(dut.in_field1_i, static_cast<uint32_t>(i * 64u), 64u, ops[i].f1);
    }
    dut.in_valid_i  = vmask;
    dut.in_tpl_id_i = tpl_pack;
    dut.in_len_i    = len_pack;
    dut.eval();

    // Latch into Stage 1 on clock edge
    Tick();
    ClearBundleInputs();
    dut.eval();

    // Sample combinational Stage 1 emission/trap BEFORE advancing Stage 1!
    auto emitted = CollectEmitted();
    if (trap_seen) *trap_seen = (dut.trap_valid_o != 0);
    if (trap_code) *trap_code = dut.trap_code_o;

    // Advance Stage 1 (updates Stack-RAT & counters)
    Tick();
    return emitted;
  }

  // Pipelined streaming of a sequence of 4-op bundles (1 bundle/cycle throughput!)
  std::vector<EmittedUop> StreamBundlesPipelined(
      const std::vector<std::vector<GuestOp>>& bundles) {
    std::vector<EmittedUop> all;
    for (size_t idx = 0; idx <= bundles.size(); ++idx) {
      // Sample Stage 1 from previous cycle BEFORE rising edge
      if (idx > 0) {
        dut.eval();
        Check(dut.trap_valid_o == 0, "pipelined stream unexpected trap");
        auto emitted = CollectEmitted();
        all.insert(all.end(), emitted.begin(), emitted.end());
      }
      // Drive Stage 0 for current bundle
      ClearBundleInputs();
      if (idx < bundles.size()) {
        uint32_t tpl_pack = 0;
        uint32_t len_pack = 0;
        uint8_t  vmask    = 0;
        for (size_t i = 0; i < bundles[idx].size() && i < EMIT_W; ++i) {
          vmask |= static_cast<uint8_t>(1u << i);
          tpl_pack |= static_cast<uint32_t>(bundles[idx][i].tpl_id) << (i * 8u);
          len_pack |= static_cast<uint32_t>(bundles[idx][i].len & 0x1Fu) << (i * 5u);
          SetBits64(dut.in_pc_i, static_cast<uint32_t>(i * 64u), 64u, bundles[idx][i].pc);
          SetBits64(dut.in_field0_i, static_cast<uint32_t>(i * 64u), 64u, bundles[idx][i].f0);
          SetBits64(dut.in_field1_i, static_cast<uint32_t>(i * 64u), 64u, bundles[idx][i].f1);
        }
        dut.in_valid_i  = vmask;
        dut.in_tpl_id_i = tpl_pack;
        dut.in_len_i    = len_pack;
      }
      Tick();
    }
    ClearBundleInputs();
    return all;
  }
};

void LoadWasmPack(Harness& h) {
  h.LoadTemplate(TID_NOP,         PackTpl(TPL_NOP, DOM_INT, 0, false, false, false, false, false, false, false, false, 0, 0));
  h.LoadTemplate(TID_GET_LOCAL_I, PackTpl(TPL_PUSH_LOCAL, DOM_INT, 0, true,  false, false, false, false, false, false, false, 0, 0));
  h.LoadTemplate(TID_SET_LOCAL_I, PackTpl(TPL_POP_LOCAL,  DOM_INT, 1, false, false, false, false, false, false, false, false, 0, 0));
  h.LoadTemplate(TID_TEE_LOCAL_I, PackTpl(TPL_TEE_LOCAL,  DOM_INT, 1, true,  false, false, false, false, false, false, false, 0, 0));
  h.LoadTemplate(TID_CONST_I32,   PackTpl(TPL_PUSH_IMM,   DOM_INT, 0, true,  false, true,  false, false, false, false, false, 15, 0));
  h.LoadTemplate(TID_I32_ADD,     PackTpl(TPL_ALU,        DOM_INT, 2, true,  false, false, false, false, false, false, false, ALU_ADDW, 2));
  h.LoadTemplate(TID_I32_SUB,     PackTpl(TPL_ALU,        DOM_INT, 2, true,  false, false, false, false, false, false, false, ALU_SUBW, 2));
  h.LoadTemplate(TID_I32_XOR,     PackTpl(TPL_ALU,        DOM_INT, 2, true,  false, false, false, false, false, false, false, ALU_XOR,  2));
  h.LoadTemplate(TID_I32_MUL,     PackTpl(TPL_MULDIV,     DOM_INT, 2, true,  false, false, false, false, false, true,  false, MD_MUL,   0));
  h.LoadTemplate(TID_I32_CLZ,     PackTpl(TPL_ALU,        DOM_INT, 1, true,  false, false, false, false, false, false, false, ALU_CLZW, 2));
  h.LoadTemplate(TID_I32_ROTL,    PackTpl(TPL_ALU,        DOM_INT, 2, true,  false, false, false, false, false, false, false, ALU_ROLW, 2));
  h.LoadTemplate(TID_I32_LT_S,    PackTpl(TPL_ALU,        DOM_INT, 2, true,  false, false, false, false, false, false, false, ALU_SLT,  2));
  h.LoadTemplate(TID_SELECT,      PackTpl(TPL_STACK_OP,   DOM_INT, 3, true,  false, false, false, false, false, false, false, STK_SELECT, 0));
  h.LoadTemplate(TID_BR_IF,       PackTpl(TPL_BRANCH,     DOM_INT, 1, false, false, true,  false, false, false, false, false, 1 /*BNE*/, 0));
  h.LoadTemplate(TID_DROP,        PackTpl(TPL_STACK_OP,   DOM_INT, 1, false, false, false, false, false, false, false, false, STK_DROP, 0));
  h.LoadTemplate(TID_DUP,         PackTpl(TPL_STACK_OP,   DOM_INT, 1, true,  false, false, false, false, false, false, false, STK_DUP,  0));
  h.LoadTemplate(TID_SWAP,        PackTpl(TPL_STACK_OP,   DOM_INT, 2, true,  false, false, false, false, false, false, false, STK_SWAP, 0));
  h.LoadTemplate(TID_I32_LOAD,    PackTpl(TPL_LINMEM_LOAD,  DOM_INT, 1, true,  false, false, false, false, false, true,  false, 0, MSZ_4B));
  h.LoadTemplate(TID_I32_STORE,   PackTpl(TPL_LINMEM_STORE, DOM_INT, 2, false, false, false, false, false, false, false, false, 0, MSZ_4B));
  h.LoadTemplate(TID_I64_LOAD,    PackTpl(TPL_LINMEM_LOAD,  DOM_INT, 1, true,  false, false, false, false, false, false, false, 0, MSZ_8B));

  // FP + Zfa
  h.LoadTemplate(TID_GET_LOCAL_F,   PackTpl(TPL_PUSH_LOCAL, DOM_FP, 0, true,  false, false, false, false, false, false, false, 0, 0));
  h.LoadTemplate(TID_SET_LOCAL_F,   PackTpl(TPL_POP_LOCAL,  DOM_FP, 1, false, false, false, false, false, false, false, false, 0, 0));
  h.LoadTemplate(TID_F64_ADD,       PackTpl(TPL_FP,         DOM_FP, 2, true,  false, false, false, false, false, false, false, FP_ADD,    0));
  h.LoadTemplate(TID_F64_MUL,       PackTpl(TPL_FP,         DOM_FP, 2, true,  false, false, false, false, false, false, false, FP_MUL,    0));
  h.LoadTemplate(TID_F64_MIN,       PackTpl(TPL_FP,         DOM_FP, 2, true,  false, false, false, false, false, false, false, FP_MINM,   0));
  h.LoadTemplate(TID_F64_NEAREST,   PackTpl(TPL_FP,         DOM_FP, 1, true,  false, false, false, false, false, false, false, FP_ROUND,  0));
  h.LoadTemplate(TID_I32_TRUNC_MOD, PackTpl(TPL_FP,         DOM_INT,1, true,  false, false, false, false, false, false, false, FP_CVTMOD, 1));

  // SIMD128 (v128 -> RVV 1.0)
  h.LoadTemplate(TID_GET_LOCAL_V, PackTpl(TPL_PUSH_LOCAL,   DOM_VEC, 0, true,  false, false, false, false, false, false, false, 0, 0));
  h.LoadTemplate(TID_SET_LOCAL_V, PackTpl(TPL_POP_LOCAL,    DOM_VEC, 1, false, false, false, false, false, false, false, false, 0, 0));
  h.LoadTemplate(TID_V128_LOAD,   PackTpl(TPL_LINMEM_LOAD,  DOM_VEC, 1, true,  false, false, false, false, false, false, false, 0, MSZ_16B));
  h.LoadTemplate(TID_V128_STORE,  PackTpl(TPL_LINMEM_STORE, DOM_VEC, 2, false, false, false, false, false, false, false, false, 0, MSZ_16B));
  h.LoadTemplate(TID_I32X4_ADD,   PackTpl(TPL_VEC,          DOM_VEC, 2, true,  false, false, false, false, false, false, false, VEC_OP_VADD, 2));
  h.LoadTemplate(TID_I32X4_MUL,   PackTpl(TPL_VEC,          DOM_VEC, 2, true,  false, false, false, false, false, false, false, VEC_OP_VMUL, 2));

  // Threads Atomics (Zacas + Zalasr + Ztso)
  h.LoadTemplate(TID_I32_CAS,     PackTpl(TPL_LINMEM_AMO,   DOM_INT, 3, true,  false, false, false, false, false, true,  true,  AMO_OP_CAS, MSZ_4B, true));
  h.LoadTemplate(TID_I32_AMO_ADD, PackTpl(TPL_LINMEM_AMO,   DOM_INT, 2, true,  false, false, false, false, false, true,  true,  AMO_OP_ADD, MSZ_4B, true));

  // Negative-control malformed template (store with macro_cont=1 -> must trap I04-I06!)
  h.LoadTemplate(TID_BAD_CONT_ST, PackTpl(TPL_LINMEM_STORE, DOM_INT, 2, false, true,  false, false, false, false, false, false, 0, MSZ_4B));

  // Direct register ALU op (for 4-wide peak burst verification)
  h.LoadTemplate(TID_REG_DIRECT,  PackTpl(TPL_REG_DIRECT,   DOM_INT, 0, true,  false, false, false, false, false, false, false, ALU_ADD, 3));
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  Harness h;
  RefRva23Backend ref;
  h.Reset();

  // =========================================================================
  // Phase 0: Default RVA23 (`mode_key == 0`) Zero-Overhead Native Bypass
  // =========================================================================
  LoadWasmPack(h);
  h.ConfigLinmem(true, RefRva23Backend::kLinmemBase, RefRva23Backend::kLinmemSize);

  h.dut.mode_key_i = 0;
  h.dut.in_valid_i = 0xFu;
  h.dut.in_tpl_id_i = (TID_I32_ADD << 24) | (TID_I32_ADD << 16) | (TID_I32_ADD << 8) | TID_I32_ADD;
  h.dut.eval();
  h.Check(h.dut.native_bypass_o == 1, "phase0: native_bypass_o must be 1 when mode_key==0");
  h.Check(h.dut.emit_valid_o == 0, "phase0: emit_valid_o must be 0 in native bypass");
  h.Check(h.dut.in_ready_o == 0, "phase0: in_ready_o must be 0 in native bypass");
  h.Check(h.dut.trap_valid_o == 0, "phase0: trap_valid_o must be 0 in native bypass");
  h.Tick();
  h.Check(h.dut.o_emit_uop_ctr_o == 0 && h.dut.o_guest_op_ctr_o == 0,
          "phase0: zero Chimera counters incremented under mode_key==0");

  // Re-enable Chimera v2 Wasm mode (mode_key = 1)
  h.dut.mode_key_i = 1;
  h.ClearBundleInputs();
  h.dut.eval();

  // =========================================================================
  // Phase 1: Hot 64-Iteration Wasm Integer Loop (Stack-RAT Folding + Zbb + Zicond + Linmem)
  // =========================================================================
  // Locals: L[0]=acc (x8), L[1]=idx (x9), L[2]=n (x10), L[3]=tmp (x11), L[4]=alt (x12)
  ref.xreg[8]  = 0;
  ref.xreg[9]  = 0;
  ref.xreg[10] = 64;
  ref.xreg[11] = 0;
  ref.xreg[12] = 0x1234;
  // Seed linear memory array [0..63] with i*7 + 3
  for (uint32_t i = 0; i < 64; ++i) {
    ref.Store32(RefRva23Backend::kLinmemBase + i * 4ULL, i * 7u + 3u);
  }

  uint32_t golden_acc = 0;
  uint32_t loop_wasm_ops = 0;
  uint32_t loop_emitted_uops = 0;

  std::vector<std::vector<GuestOp>> loop_bundles;
  for (uint32_t iter = 0; iter < 64; ++iter) {
    const uint64_t byte_off = static_cast<uint64_t>(iter * 4u);
    const uint64_t pc_base  = 0x1000ULL + iter * 32ULL;

    // Bundle A (4 Wasm ops -> 1 native LW L[3], base+off!):
    //   local.get 1; i32.load(off); local.set 3; nop -> folds into 1 native LOAD!
    // Actually: local.get 1 (push L[1]), i32.load (pops L[1], pushes T), local.set 3 (folds rd->L[3]!)
    // + local.get 0 (push L[0]) in lane 3? Even cleaner: 4-op chain!
    // Bundle 1 (4 Wasm ops -> 1 native LW L[3], ea!):
    //   local.get 1; i32.load; local.set 3  (3 Wasm ops -> 1 native LOAD uop!)
    // Bundle 2 (4 Wasm ops -> 1 native ADDW L[0], L[0], L[3]!):
    //   local.get 0; local.get 3; i32.add; local.set 0  (4 Wasm ops -> 1 native ADDW uop!)
    // Bundle 3 (4 Wasm ops -> 2 native Zbb uops: CLZW + XOR!):
    //   local.get 0; i32.clz; local.get 3; i32.xor
    // Bundle 4 (4 Wasm ops -> 1 native ADDIW L[1], L[1], 1 + fold prior into L[0]!):
    //   local.set 0; local.get 1; i32.const 1; i32.add  (followed by local.set 1!)
    // Let's structure cleanly so every 4-op bundle leaves sp=0:
    // B1 (3 ops -> 1 uop): get L[1], i32.load(ea=byte_off), set L[3]
    loop_bundles.push_back({
        {TID_GET_LOCAL_I, pc_base + 0, 2, 1, 0},
        {TID_I32_LOAD,    pc_base + 2, 3, byte_off, 0},
        {TID_SET_LOCAL_I, pc_base + 5, 2, 3, 0},
    });
    // B2 (4 ops -> 1 uop): get L[0], get L[3], i32.add, set L[0]
    loop_bundles.push_back({
        {TID_GET_LOCAL_I, pc_base + 7,  2, 0, 0},
        {TID_GET_LOCAL_I, pc_base + 9,  2, 3, 0},
        {TID_I32_ADD,     pc_base + 11, 1, 0, 0},
        {TID_SET_LOCAL_I, pc_base + 12, 2, 0, 0},
    });
    // B3 (3 ops -> 1 uop, Zbb clzw): get L[0], i32.clz, set L[4]
    loop_bundles.push_back({
        {TID_GET_LOCAL_I, pc_base + 14, 2, 0, 0},
        {TID_I32_CLZ,     pc_base + 16, 1, 0, 0},
        {TID_SET_LOCAL_I, pc_base + 17, 2, 4, 0},
    });
    // B4 (4 ops -> 1 uop, Zbb rolw): get L[0], get L[4], i32.rotl, set L[0]
    loop_bundles.push_back({
        {TID_GET_LOCAL_I, pc_base + 19, 2, 0, 0},
        {TID_GET_LOCAL_I, pc_base + 21, 2, 4, 0},
        {TID_I32_ROTL,    pc_base + 23, 1, 0, 0},
        {TID_SET_LOCAL_I, pc_base + 24, 2, 0, 0},
    });
    // B5 (4 ops -> 1 uop, imm-folded ADDIW L[1], L[1], 1!):
    //   get L[1], i32.const 1, i32.add, set L[1]
    loop_bundles.push_back({
        {TID_GET_LOCAL_I, pc_base + 26, 2, 1, 0},
        {TID_CONST_I32,   pc_base + 28, 2, 1, 0},
        {TID_I32_ADD,     pc_base + 30, 1, 0, 0},
        {TID_SET_LOCAL_I, pc_base + 31, 2, 1, 0},
    });
    // B6 (4 ops -> 2 uops: SLT + BR_IF): get L[1], get L[2], i32.lt_s, br_if(loop)
    loop_bundles.push_back({
        {TID_GET_LOCAL_I, pc_base + 33, 2, 1, 0},
        {TID_GET_LOCAL_I, pc_base + 35, 2, 2, 0},
        {TID_I32_LT_S,    pc_base + 37, 1, 0, 0},
        {TID_BR_IF,       pc_base + 38, 2, 0x1000ULL, 0},
    });

    // Golden reference math for iteration `iter`
    const uint32_t v = iter * 7u + 3u;
    golden_acc += v;
    const uint32_t clz_v = RefRva23Backend::Clz32(golden_acc);
    golden_acc = RefRva23Backend::Rol32(golden_acc, clz_v);
    loop_wasm_ops += 22u;
  }

  const uint32_t cyc_before_loop = static_cast<uint32_t>(h.cycles);
  auto loop_uops = h.StreamBundlesPipelined(loop_bundles);
  const uint32_t loop_cycles = static_cast<uint32_t>(h.cycles) - cyc_before_loop;
  loop_emitted_uops = static_cast<uint32_t>(loop_uops.size());

  for (const auto& u : loop_uops) {
    ref.Exec(u);
  }
  const uint32_t got_acc = static_cast<uint32_t>(ref.xreg[8]);
  const uint32_t got_idx = static_cast<uint32_t>(ref.xreg[9]);
  const double loop_ratio = static_cast<double>(loop_emitted_uops) / static_cast<double>(loop_wasm_ops);
  h.Check(got_acc == golden_acc, "phase1: 64-iter Wasm loop acc mismatch");
  h.Check(got_idx == 64u, "phase1: 64-iter Wasm loop idx mismatch");
  h.Check(h.dut.sp_depth_o == 0, "phase1: Stack-RAT depth must return to 0 after loop");
  h.Check(loop_ratio < 0.60, "phase1: uop/Wasm-op ratio must be < 0.60 via Stack-RAT folding");

  // Test Zicond `select` (3 native uops emitted in 1 single cycle, folded into L[4]!)
  ref.xreg[8]  = 0xAAAA1111ULL;
  ref.xreg[9]  = 0xBBBB2222ULL;
  ref.xreg[10] = 1ULL;  // cond != 0 -> selects v1 (L[0])
  auto sel_prep = h.IssueBundleAndCapture({
      {TID_GET_LOCAL_I, 0x2000, 2, 0, 0},
      {TID_GET_LOCAL_I, 0x2002, 2, 1, 0},
      {TID_GET_LOCAL_I, 0x2004, 2, 2, 0},
  });
  h.Check(sel_prep.empty() && h.dut.sp_depth_o == 3, "phase1-zicond: 3 local.gets emit 0 uops, sp==3");
  auto sel_uops = h.IssueBundleAndCapture({
      {TID_SELECT,      0x2006, 1, 0, 0},
      {TID_SET_LOCAL_I, 0x2007, 2, 4, 0},
  });
  h.Check(sel_uops.size() == 3, "phase1-zicond: select+local.set folds into 3-uop Zicond AtomicMacro in 1 cycle");
  if (sel_uops.size() == 3) {
    h.Check(sel_uops[0].op == ALU_CZERO_EQZ && sel_uops[0].macro_first && !sel_uops[0].macro_last,
            "phase1-zicond: uop0 is czero.eqz (macro_first=1, macro_last=0)");
    h.Check(sel_uops[1].op == ALU_CZERO_NEZ && !sel_uops[1].macro_first && !sel_uops[1].macro_last,
            "phase1-zicond: uop1 is czero.nez (macro_first=0, macro_last=0)");
    h.Check(sel_uops[2].op == ALU_OR && !sel_uops[2].macro_first && sel_uops[2].macro_last &&
            sel_uops[2].rd == 12,
            "phase1-zicond: uop2 is or folded directly to L[4] (x12) with macro_last=1");
    for (const auto& u : sel_uops) ref.Exec(u);
    h.Check(ref.xreg[12] == 0xAAAA1111ULL, "phase1-zicond: executed Zicond select result exact");
  }

  // =========================================================================
  // Phase 2: Scalar IEEE-754 FP + Zfa (`FP_MINM`, `FP_ROUND`, `FP_CVTMOD`, `FP_ADD`, `FP_MUL`)
  // =========================================================================
  auto fp_uops = h.StreamBundlesPipelined({
      // 4 Wasm ops -> 1 native Zfa FP_MINM f10, f8, f9!
      {{TID_GET_LOCAL_F, 0x3000, 2, 0, 0},
       {TID_GET_LOCAL_F, 0x3002, 2, 1, 0},
       {TID_F64_MIN,     0x3004, 1, 0, 0},
       {TID_SET_LOCAL_F, 0x3005, 2, 2, 0}},
      // 3 Wasm ops -> 1 native Zfa FP_ROUND f11, f10!
      {{TID_GET_LOCAL_F, 0x3007, 2, 2, 0},
       {TID_F64_NEAREST, 0x3009, 1, 0, 0},
       {TID_SET_LOCAL_F, 0x300A, 2, 3, 0}},
      // 3 Wasm ops -> 1 native Zfa FP_CVTMOD x12, f11!
      {{TID_GET_LOCAL_F,   0x300C, 2, 3, 0},
       {TID_I32_TRUNC_MOD, 0x300E, 1, 0, 0},
       {TID_SET_LOCAL_I,   0x300F, 2, 4, 0}},
  });
  h.Check(fp_uops.size() == 3, "phase2-zfa: 10 Wasm FP/Zfa ops fold to 3 native Zfa uops");
  if (fp_uops.size() == 3) {
    h.Check(fp_uops[0].cls == UOP_FP && fp_uops[0].op == FP_MINM && fp_uops[0].rd == 10 &&
            fp_uops[0].rs1 == 8 && fp_uops[0].rs2 == 9,
            "phase2-zfa: f64.min -> native Zfa FP_MINM f10, f8, f9");
    h.Check(fp_uops[1].cls == UOP_FP && fp_uops[1].op == FP_ROUND && fp_uops[1].rd == 11 &&
            fp_uops[1].rs1 == 10,
            "phase2-zfa: f64.nearest -> native Zfa FP_ROUND f11, f10");
    h.Check(fp_uops[2].cls == UOP_FP && fp_uops[2].op == FP_CVTMOD && fp_uops[2].rd == 12 &&
            fp_uops[2].rs1 == 11,
            "phase2-zfa: i32.trunc_sat -> native Zfa FP_CVTMOD x12, f11");
  }

  // =========================================================================
  // Phase 3: Wasm SIMD128 (`v128` -> RVV 1.0 `16B` Load/Store + `i32x4.add`/`mul`)
  // =========================================================================
  for (uint32_t lane = 0; lane < 4; ++lane) {
    ref.Store32(RefRva23Backend::kLinmemBase + 0x400ULL + lane * 4ULL, 10u + lane);
    ref.Store32(RefRva23Backend::kLinmemBase + 0x410ULL + lane * 4ULL, 20u + lane * 2u);
  }
  auto vec_uops = h.StreamBundlesPipelined({
      // v128.load(0x400) -> v8
      {{TID_GET_LOCAL_I, 0x4000, 2, 0, 0},
       {TID_V128_LOAD,   0x4002, 3, 0x400ULL, 0},
       {TID_SET_LOCAL_V, 0x4005, 2, 0, 0}},
      // v128.load(0x410) -> v9
      {{TID_GET_LOCAL_I, 0x4007, 2, 0, 0},
       {TID_V128_LOAD,   0x4009, 3, 0x410ULL, 0},
       {TID_SET_LOCAL_V, 0x400C, 2, 1, 0}},
      // i32x4.add(v8, v9) -> v10
      {{TID_GET_LOCAL_V, 0x400E, 2, 0, 0},
       {TID_GET_LOCAL_V, 0x4010, 2, 1, 0},
       {TID_I32X4_ADD,   0x4012, 2, 0, 0},
       {TID_SET_LOCAL_V, 0x4014, 2, 2, 0}},
      // i32x4.mul(v10, v8) -> v11
      {{TID_GET_LOCAL_V, 0x4016, 2, 2, 0},
       {TID_GET_LOCAL_V, 0x4018, 2, 0, 0},
       {TID_I32X4_MUL,   0x401A, 2, 0, 0},
       {TID_SET_LOCAL_V, 0x401C, 2, 3, 0}},
      // v128.store(0x420, v11)
      {{TID_GET_LOCAL_I, 0x401E, 2, 0, 0},
       {TID_GET_LOCAL_V, 0x4020, 2, 3, 0},
       {TID_V128_STORE,  0x4022, 3, 0x420ULL, 0}},
  });
  h.Check(vec_uops.size() == 5, "phase3-rvv: 17 Wasm v128 ops fold to 5 native RVV 1.0 uops");
  for (const auto& u : vec_uops) {
    h.Check(u.cls == UOP_VEC && u.dom == DOM_VEC, "phase3-rvv: emitted uop targets native RVV UOP_VEC");
    if (u.is_linmem) {
      h.Check(u.mem_size == MSZ_16B && u.bounds_ok, "phase3-rvv: 16B v128 linmem bounds checked");
    }
    ref.Exec(u);
  }
  for (uint32_t lane = 0; lane < 4; ++lane) {
    const uint32_t a = 10u + lane;
    const uint32_t b = 20u + lane * 2u;
    const uint32_t exp = (a + b) * a;
    const uint32_t got = ref.Load32(RefRva23Backend::kLinmemBase + 0x420ULL + lane * 4ULL);
    h.Check(got == exp, "phase3-rvv: v128 i32x4 (a+b)*a lane result exact");
  }

  // =========================================================================
  // Phase 4: Wasm Threads Atomics (`Zacas` `amocas.w` + `Zalasr` + `Ztso`)
  //          + `I04-I06` Store-Before-Macro-Last Violation Block
  // =========================================================================
  ref.Store32(RefRva23Backend::kLinmemBase + 0x500ULL, 0xCAFE0001u);
  ref.xreg[8]  = 0x500ULL;
  ref.xreg[9]  = 0xCAFE0001u;  // expected
  ref.xreg[10] = 0xBEEF0002u;  // replacement
  auto cas_prep = h.IssueBundleAndCapture({
      {TID_GET_LOCAL_I, 0x5000, 2, 0, 0},
      {TID_GET_LOCAL_I, 0x5002, 2, 1, 0},
      {TID_GET_LOCAL_I, 0x5004, 2, 2, 0},
  });
  h.Check(cas_prep.empty() && h.dut.sp_depth_o == 3, "phase4-zacas: 3 local.gets push addr/exp/rep");
  auto cas_uops = h.IssueBundleAndCapture({
      {TID_I32_CAS,     0x5006, 3, 0x500ULL, 0},
      {TID_SET_LOCAL_I, 0x5009, 2, 3, 0},
  });
  h.Check(cas_uops.size() == 1, "phase4-zacas: cmpxchg+local.set folds to 1 native Zacas amocas.w uop");
  if (cas_uops.size() == 1) {
    const auto& u = cas_uops[0];
    h.Check(u.is_amo && u.op == AMO_OP_CAS && u.amo_aq && u.amo_rl && u.ztso &&
            u.bounds_ok && u.macro_first && u.macro_last && u.store_auth && u.rd == 11,
            "phase4-zacas: exact Zacas/Zalasr/Ztso/bounds/AtomicMacro metadata");
    ref.Exec(u);
    h.Check(static_cast<uint32_t>(ref.xreg[11]) == 0xCAFE0001u, "phase4-zacas: returned old value exact");
    h.Check(ref.Load32(RefRva23Backend::kLinmemBase + 0x500ULL) == 0xBEEF0002u,
            "phase4-zacas: memory atomically swapped to replacement");
  }

  // Negative check: I04-I06 forbids store/AMO/MMIO before macro_last
  bool trap_seen = false;
  uint8_t trap_code = 0;
  auto bad_st = h.IssueBundleAndCapture({
      {TID_GET_LOCAL_I, 0x5100, 2, 0, 0},
      {TID_GET_LOCAL_I, 0x5102, 2, 1, 0},
      {TID_BAD_CONT_ST, 0x5104, 3, 0x100ULL, 0},
  }, &trap_seen, &trap_code);
  h.Check(bad_st.empty() && trap_seen && trap_code == FAULT_ATOMIC_MACRO_VIOL,
          "phase4-i04: store with macro_cont=1 trapped FAULT_ATOMIC_MACRO_VIOL with 0 uops emitted");

  // =========================================================================
  // Phase 5: Zero-Cycle Linear-Memory Sandbox Bounds Guard & OOB Wrap Traps
  // =========================================================================
  const uint32_t oob_before = h.dut.o_oob_trap_ctr_o;
  struct BoundsCase {
    const char* name;
    uint8_t     tid;
    uint64_t    f0;
    uint64_t    f1;
    bool        expect_oob;
  };
  const BoundsCase bcases[] = {
      {"exact_inbounds_4B",      TID_I32_LOAD,  65532ULL,                  0ULL,     false},
      {"exact_inbounds_16B_v128",TID_V128_LOAD, 65520ULL,                  0ULL,     false},
      {"oob_straddle_4B",        TID_I32_LOAD,  65533ULL,                  0ULL,     true},
      {"oob_straddle_16B_v128",  TID_V128_LOAD, 65524ULL,                  0ULL,     true},
      {"oob_32bit_wrap",         TID_I32_LOAD,  0xFFFFFFF0ULL,             0x20ULL,  true},
      {"oob_64bit_wrap",         TID_I64_LOAD,  0xFFFFFFFFFFFFFFF8ULL,     0x10ULL,  true},
      {"oob_limit_exact_start",  TID_I32_LOAD,  65536ULL,                  0ULL,     true},
  };
  for (const auto& bc : bcases) {
    // Push dummy addr slot and test bounds guard
    auto u = h.IssueBundleAndCapture({
        {TID_GET_LOCAL_I, 0x6000, 2, 0, 0},
        {bc.tid,          0x6002, 3, bc.f0, bc.f1},
        {TID_DROP,        0x6005, 1, 0, 0},
    }, &trap_seen, &trap_code);
    if (bc.expect_oob) {
      h.Check(u.empty() && trap_seen && trap_code == FAULT_LINMEM_OOB,
              std::string("phase5-oob: ") + bc.name + " must trap OOB with 0 emitted uops");
    } else {
      h.Check(u.size() == 1 && !trap_seen && u[0].bounds_ok && u[0].is_linmem,
              std::string("phase5-oob: ") + bc.name + " must emit bounds-checked uop");
    }
  }
  h.Check(h.dut.o_oob_trap_ctr_o == oob_before + 5u,
          "phase5-oob: all 5 OOB traps counted cleanly");

  // =========================================================================
  // Phase 6: O(1) 1-Cycle Stack-RAT Checkpoint/Rollback & Spill/Underflow Traps
  // =========================================================================
  // Commit arch snapshot at sp=0
  h.dut.arch_commit_i = 1;
  h.Tick();
  h.dut.arch_commit_i = 0;

  // Push 3 locals -> sp=3, save branch checkpoint 2
  h.IssueBundleAndCapture({
      {TID_GET_LOCAL_I, 0x7000, 2, 0, 0},
      {TID_GET_LOCAL_I, 0x7002, 2, 1, 0},
      {TID_GET_LOCAL_I, 0x7004, 2, 2, 0},
  });
  h.Check(h.dut.sp_depth_o == 3 && h.dut.tos_reg_o == 10,
          "phase6-ckpt: sp==3, TOS==L[2](x10)");
  h.dut.ckpt_save_i    = 1;
  h.dut.ckpt_save_id_i = 2;
  h.Tick();
  h.dut.ckpt_save_i = 0;

  // Speculatively push 3 more locals -> sp=6
  h.IssueBundleAndCapture({
      {TID_GET_LOCAL_I, 0x7006, 2, 3, 0},
      {TID_GET_LOCAL_I, 0x7008, 2, 4, 0},
      {TID_GET_LOCAL_I, 0x700A, 2, 5, 0},
  });
  h.Check(h.dut.sp_depth_o == 6 && h.dut.tos_reg_o == 13,
          "phase6-ckpt: speculative sp==6, TOS==L[5](x13)");

  // 1-cycle O(1) branch mispredict rollback to checkpoint 2!
  h.dut.rollback_valid_i   = 1;
  h.dut.rollback_to_arch_i = 0;
  h.dut.rollback_ckpt_id_i = 2;
  h.Tick();
  h.dut.rollback_valid_i = 0;
  h.dut.eval();
  h.Check(h.dut.sp_depth_o == 3 && h.dut.tos_reg_o == 10,
          "phase6-ckpt: 1-cycle O(1) branch rollback restored sp==3 & TOS==x10");

  // 1-cycle O(1) exception rollback to committed arch snapshot (sp==0)
  h.dut.rollback_valid_i   = 1;
  h.dut.rollback_to_arch_i = 1;
  h.Tick();
  h.dut.rollback_valid_i = 0;
  h.dut.eval();
  h.Check(h.dut.sp_depth_o == 0,
          "phase6-ckpt: 1-cycle O(1) exception rollback restored arch sp==0");

  // Underflow trap at sp==0
  auto unf = h.IssueBundleAndCapture({{TID_DROP, 0x7100, 1, 0, 0}}, &trap_seen, &trap_code);
  h.Check(unf.empty() && trap_seen && trap_code == FAULT_STACK_UNDERFLOW && h.dut.sp_depth_o == 0,
          "phase6-stack: stack underflow cleanly trapped at sp==0");

  // Fill stack to 16 and verify clean overflow spill trap on 17th push
  for (int b = 0; b < 4; ++b) {
    h.IssueBundleAndCapture({
        {TID_GET_LOCAL_I, 0x7200 + b * 8ULL, 2, 0, 0},
        {TID_GET_LOCAL_I, 0x7202 + b * 8ULL, 2, 1, 0},
        {TID_GET_LOCAL_I, 0x7204 + b * 8ULL, 2, 2, 0},
        {TID_GET_LOCAL_I, 0x7206 + b * 8ULL, 2, 3, 0},
    });
  }
  h.Check(h.dut.sp_depth_o == 16, "phase6-stack: filled Stack-RAT cleanly to sp==16");
  auto ovf = h.IssueBundleAndCapture({{TID_GET_LOCAL_I, 0x7240, 2, 0, 0}}, &trap_seen, &trap_code);
  h.Check(ovf.empty() && trap_seen && trap_code == FAULT_STACK_OVERFLOW && h.dut.sp_depth_o == 16,
          "phase6-stack: 17th push trapped FAULT_STACK_OVERFLOW without corrupting sp==16");

  // Roll back to arch sp==0
  h.dut.rollback_valid_i   = 1;
  h.dut.rollback_to_arch_i = 1;
  h.Tick();
  h.dut.rollback_valid_i = 0;

  // =========================================================================
  // Phase 7: Sustained 4 Native RVA23 Uops/Cycle Peak Burst Verification
  // =========================================================================
  auto burst4 = h.IssueBundleAndCapture({
      {TID_REG_DIRECT, 0x8000, 4, (1u) | (8u << 8) | (9u << 16), 0},
      {TID_REG_DIRECT, 0x8004, 4, (2u) | (10u << 8) | (11u << 16), 0},
      {TID_REG_DIRECT, 0x8008, 4, (3u) | (12u << 8) | (13u << 16), 0},
      {TID_REG_DIRECT, 0x800C, 4, (4u) | (14u << 8) | (15u << 16), 0},
  });
  h.Check(burst4.size() == 4, "phase7-peak4: emitted full 4 native RVA23 uops in 1 cycle");
  h.Check(h.peak_uops_per_cyc == 4u, "phase7-peak4: peak_uops_per_cyc == 4");

  const uint32_t tot_gops  = h.dut.o_guest_op_ctr_o;
  const uint32_t tot_uops  = h.dut.o_emit_uop_ctr_o;
  const uint32_t tot_folds = h.dut.o_fold_ctr_o;
  const double tot_ratio   = tot_gops ? (static_cast<double>(tot_uops) / static_cast<double>(tot_gops)) : 1.0;

  std::printf(
      "CHIMERA_V2_EMITTER_E2E: errors=%d loop_wasm_ops=%u loop_uops=%u "
      "loop_uops_per_wasm=%.4f loop_cycles=%u peak_uops_cyc=%u "
      "total_guest_ops=%u total_emit_uops=%u total_uops_per_op=%.4f "
      "stack_folds=%u oob_traps=%u rollbacks=%u\n",
      h.errors, loop_wasm_ops, loop_emitted_uops, loop_ratio, loop_cycles,
      h.peak_uops_per_cyc, tot_gops, tot_uops, tot_ratio, tot_folds,
      h.dut.o_oob_trap_ctr_o, h.dut.o_rollback_ctr_o);

  h.Check(tot_ratio < 0.60, "overall emitted uops/Wasm-op ratio must be < 0.60");

  if (h.errors == 0) {
    std::printf("RESULT: PASS\n");
    return 0;
  }
  std::printf("RESULT: FAIL (%d error(s))\n", h.errors);
  return 1;
}
