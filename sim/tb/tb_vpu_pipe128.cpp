// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- Wave 15A-2 Comprehensive Verilator Verification & II=1 Throughput
// Suite for Compact Pipelined 1x/2x128-bit RVV 1.0 & Wasm-v128 VPU
// (`mosaic_vpu_pipe128`) covering BOTH VEC_FP64_MODE=1 (2-Phase Shared FP64
// Split) AND VEC_FP64_MODE=0 (FP64 Trap Mode).
//
// Compile for VPU_LANES=1|2 and VEC_FP64_MODE=0|1:
//   verilator --cc --exe --build -Wall -Wno-DECLFILENAME \
//     -Ibuild/p3/rtl -Irtl/core -Irtl/common --top-module mosaic_vpu_pipe128 \
//     -GVPU_LANES=1 -GVEC_FP64_MODE=1 \
//     -CFLAGS "-std=c++17 -Wall -Wextra -Wshadow -DVPU_LANES=1 -DVEC_FP64_MODE=1" \
//     rtl/core/mosaic_pkg.sv rtl/core/mosaic_fpu.sv rtl/core/mosaic_vpu_pipe128.sv \
//     sim/tb/tb_vpu_pipe128.cpp

#include <verilated.h>

#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "Vmosaic_vpu_pipe128.h"

#ifndef VPU_LANES
#define VPU_LANES 1
#endif

#ifndef VEC_FP64_MODE
#define VEC_FP64_MODE 1
#endif

namespace {

constexpr int kLanes    = VPU_LANES;
constexpr int kFp64Mode = VEC_FP64_MODE;
constexpr int kWords    = kLanes * 4;  // 32-bit words in VlWide<kWords>
constexpr int kBytes    = kLanes * 16;

// Integer / Zvbb / Wasm-v128 opcodes (matching mosaic_vpu_pipe128.sv)
constexpr uint8_t VOP_ADD       = 0;
constexpr uint8_t VOP_SUB       = 1;
constexpr uint8_t VOP_RSUB      = 2;
constexpr uint8_t VOP_AND       = 3;
constexpr uint8_t VOP_OR        = 4;
constexpr uint8_t VOP_XOR       = 5;
constexpr uint8_t VOP_ANDN      = 6;
constexpr uint8_t VOP_NOT       = 7;
constexpr uint8_t VOP_SLL       = 8;
constexpr uint8_t VOP_SRL       = 9;
constexpr uint8_t VOP_SRA       = 10;
constexpr uint8_t VOP_ROL       = 11;
constexpr uint8_t VOP_ROR       = 12;
constexpr uint8_t VOP_MINU      = 13;
constexpr uint8_t VOP_MIN       = 14;
constexpr uint8_t VOP_MAXU      = 15;
constexpr uint8_t VOP_MAX       = 16;
constexpr uint8_t VOP_MSEQ      = 17;
constexpr uint8_t VOP_MSNE      = 18;
constexpr uint8_t VOP_MSLTU     = 19;
constexpr uint8_t VOP_MSLT      = 20;
constexpr uint8_t VOP_MSLEU     = 21;
constexpr uint8_t VOP_MSLE      = 22;
constexpr uint8_t VOP_MSGTU     = 23;
constexpr uint8_t VOP_MSGT      = 24;
constexpr uint8_t VOP_SADDU     = 25;
constexpr uint8_t VOP_SADD      = 26;
constexpr uint8_t VOP_SSUBU     = 27;
constexpr uint8_t VOP_SSUB      = 28;
constexpr uint8_t VOP_AADDU     = 29;
constexpr uint8_t VOP_AADD      = 30;
constexpr uint8_t VOP_ASUBU     = 31;
constexpr uint8_t VOP_ASUB      = 32;
constexpr uint8_t VOP_MUL       = 33;
constexpr uint8_t VOP_MULH      = 34;
constexpr uint8_t VOP_MULHU     = 35;
constexpr uint8_t VOP_MULHSU    = 36;
constexpr uint8_t VOP_MACC      = 37;
constexpr uint8_t VOP_NMSAC     = 38;
constexpr uint8_t VOP_MADD      = 39;
constexpr uint8_t VOP_NMSUB     = 40;
constexpr uint8_t VOP_BREV      = 41;
constexpr uint8_t VOP_BREV8     = 42;
constexpr uint8_t VOP_REV8      = 43;
constexpr uint8_t VOP_CLZ       = 44;
constexpr uint8_t VOP_CTZ       = 45;
constexpr uint8_t VOP_CPOP      = 46;
constexpr uint8_t VOP_BITSELECT = 47;
constexpr uint8_t VOP_SWIZZLE   = 48;
constexpr uint8_t VOP_SHUFFLE   = 49;
constexpr uint8_t VOP_ABS       = 50;
constexpr uint8_t VOP_NEG       = 51;
constexpr uint8_t VOP_DOT_I16S  = 52;
constexpr uint8_t VOP_MERGE     = 53;
constexpr uint8_t VOP_BITMASK   = 54;
constexpr uint8_t VOP_DOT_I8S   = 55;
constexpr uint8_t VOP_DOT_I8U   = 56;
constexpr uint8_t VOP_DOT_I8SU  = 57;

// Floating-point / Zvfh / Zvfbfwma / Wasm-FP opcodes
constexpr uint8_t VFOP_ADD        = 0;
constexpr uint8_t VFOP_SUB        = 1;
constexpr uint8_t VFOP_RSUB       = 2;
constexpr uint8_t VFOP_MUL        = 3;
constexpr uint8_t VFOP_DIV        = 4;
constexpr uint8_t VFOP_RDIV       = 5;
constexpr uint8_t VFOP_SQRT       = 6;
constexpr uint8_t VFOP_MIN        = 7;
constexpr uint8_t VFOP_MAX        = 8;
constexpr uint8_t VFOP_SGNJ       = 9;
constexpr uint8_t VFOP_SGNJN      = 10;
constexpr uint8_t VFOP_SGNJX      = 11;
constexpr uint8_t VFOP_MFEQ       = 12;
constexpr uint8_t VFOP_MFNE       = 13;
constexpr uint8_t VFOP_MFLT       = 14;
constexpr uint8_t VFOP_MFLE       = 15;
constexpr uint8_t VFOP_MFGT       = 16;
constexpr uint8_t VFOP_MFGE       = 17;
constexpr uint8_t VFOP_MACC       = 18;
constexpr uint8_t VFOP_NMACC      = 19;
constexpr uint8_t VFOP_MSAC       = 20;
constexpr uint8_t VFOP_NMSAC      = 21;
constexpr uint8_t VFOP_MADD       = 22;
constexpr uint8_t VFOP_WFMACCBF16 = 26;
constexpr uint8_t VFOP_CVT_XU_F   = 27;
constexpr uint8_t VFOP_CVT_X_F    = 28;
constexpr uint8_t VFOP_CVT_F_XU   = 29;
constexpr uint8_t VFOP_CVT_F_X    = 30;
constexpr uint8_t VFOP_CVT_RTZ_XU = 31;
constexpr uint8_t VFOP_CVT_RTZ_X  = 32;
constexpr uint8_t VFOP_CLASS      = 33;
constexpr uint8_t VFOP_REC7       = 34;
constexpr uint8_t VFOP_RSQRT7     = 35;
constexpr uint8_t VFOP_WCVT_FF    = 36;
constexpr uint8_t VFOP_NCVT_FF    = 37;
constexpr uint8_t VFOP_NCVT_ROD   = 38;
constexpr uint8_t VFOP_ABS        = 39;
constexpr uint8_t VFOP_NEG        = 40;
constexpr uint8_t VFOP_WFADD      = 41;
constexpr uint8_t VFOP_WFMACC     = 44;

constexpr uint8_t FORM_VV = 0;
constexpr uint8_t FORM_VX = 1;

constexpr uint8_t FP_FMT_D    = 0;
constexpr uint8_t FP_FMT_S    = 1;
constexpr uint8_t FP_FMT_H    = 2;
constexpr uint8_t FP_FMT_BF16 = 3;

constexpr uint8_t FL_NX = 0x01;
constexpr uint8_t FL_NV = 0x10;

struct VecData {
  std::array<uint8_t, kBytes> b{};

  uint8_t u8(int i) const { return b[static_cast<size_t>(i)]; }
  void set_u8(int i, uint8_t v) { b[static_cast<size_t>(i)] = v; }

  uint16_t u16(int i) const {
    uint16_t v = 0;
    std::memcpy(&v, &b[static_cast<size_t>(i * 2)], 2);
    return v;
  }
  void set_u16(int i, uint16_t v) { std::memcpy(&b[static_cast<size_t>(i * 2)], &v, 2); }

  uint32_t u32(int i) const {
    uint32_t v = 0;
    std::memcpy(&v, &b[static_cast<size_t>(i * 4)], 4);
    return v;
  }
  void set_u32(int i, uint32_t v) { std::memcpy(&b[static_cast<size_t>(i * 4)], &v, 4); }

  uint64_t u64(int i) const {
    uint64_t v = 0;
    std::memcpy(&v, &b[static_cast<size_t>(i * 8)], 8);
    return v;
  }
  void set_u64(int i, uint64_t v) { std::memcpy(&b[static_cast<size_t>(i * 8)], &v, 8); }

  bool operator==(const VecData& o) const { return b == o.b; }
};

uint32_t f32_to_bits(float v) {
  uint32_t u = 0;
  std::memcpy(&u, &v, 4);
  return u;
}
float bits_to_f32(uint32_t u) {
  float v = 0.0f;
  std::memcpy(&v, &u, 4);
  return v;
}
uint64_t f64_to_bits(double v) {
  uint64_t u = 0;
  std::memcpy(&u, &v, 8);
  return u;
}
double bits_to_f64(uint64_t u) {
  double v = 0.0;
  std::memcpy(&v, &u, 8);
  return v;
}

uint16_t f32_to_bf16_rne(float f) {
  uint32_t u = f32_to_bits(f);
  if ((u & 0x7F800000U) == 0x7F800000U && (u & 0x007FFFFFU) != 0) {
    return 0x7FC0U;
  }
  uint32_t lsb = (u >> 16) & 1U;
  uint32_t rbias = 0x7FFFU + lsb;
  return static_cast<uint16_t>((u + rbias) >> 16);
}

float bf16_to_f32(uint16_t h) {
  return bits_to_f32(static_cast<uint32_t>(h) << 16);
}

uint8_t bitrev8(uint8_t x) {
  uint8_t r = 0;
  for (int i = 0; i < 8; i++) {
    if ((x >> i) & 1U) r |= static_cast<uint8_t>(1U << (7 - i));
  }
  return r;
}

uint64_t bitrev_n(uint64_t x, int bits) {
  uint64_t r = 0;
  for (int i = 0; i < bits; i++) {
    if ((x >> i) & 1ULL) r |= (1ULL << (bits - 1 - i));
  }
  return r;
}

uint64_t byterev_n(uint64_t x, int bytes) {
  uint64_t r = 0;
  for (int i = 0; i < bytes; i++) {
    uint64_t byte_v = (x >> (i * 8)) & 0xFFULL;
    r |= (byte_v << ((bytes - 1 - i) * 8));
  }
  return r;
}

int clz_n(uint64_t x, int bits) {
  uint64_t mask = (bits == 64) ? ~0ULL : ((1ULL << bits) - 1ULL);
  x &= mask;
  if (x == 0) return bits;
  int c = 0;
  for (int i = bits - 1; i >= 0; i--) {
    if ((x >> i) & 1ULL) break;
    c++;
  }
  return c;
}

int ctz_n(uint64_t x, int bits) {
  uint64_t mask = (bits == 64) ? ~0ULL : ((1ULL << bits) - 1ULL);
  x &= mask;
  if (x == 0) return bits;
  int c = 0;
  for (int i = 0; i < bits; i++) {
    if ((x >> i) & 1ULL) break;
    c++;
  }
  return c;
}

int popc_n(uint64_t x, int bits) {
  uint64_t mask = (bits == 64) ? ~0ULL : ((1ULL << bits) - 1ULL);
  x &= mask;
  int c = 0;
  for (int i = 0; i < bits; i++) c += static_cast<int>((x >> i) & 1ULL);
  return c;
}

struct Req {
  bool     is_fp     = false;
  bool     is_wasm   = false;
  uint8_t  fp_fmt    = 0;
  uint8_t  op        = 0;
  uint8_t  form      = FORM_VV;
  uint8_t  vsew      = 2;
  bool     vta       = false;
  bool     vma       = false;
  uint8_t  vxrm      = 0;
  uint8_t  frm       = 0;
  uint8_t  vl        = static_cast<uint8_t>(kLanes * 16);
  uint8_t  vstart    = 0;
  uint8_t  elem_base = 0;
  bool     mask_en   = false;
  bool     use_vrf   = false;
  uint8_t  vd        = 0;
  uint8_t  vs1       = 0;
  uint8_t  vs2       = 0;
  uint64_t scalar    = 0;
  VecData  vs2_data{};
  VecData  vs1_data{};
  VecData  vd_old{};
  uint32_t mask      = 0xFFFFFFFFU;
  uint8_t  tag       = 0;
};

struct Rsp {
  VecData  data{};
  uint32_t mask      = 0;
  bool     is_mask   = false;
  uint8_t  fflags    = 0;
  bool     vxsat     = false;
  bool     illegal   = false;
  bool     fp64_trap = false;
  uint8_t  tag       = 0;
  uint8_t  vd        = 0;
};

class Harness {
 public:
  Vmosaic_vpu_pipe128 dut;
  uint64_t cycles = 0;
  uint64_t checks = 0;
  uint64_t errors = 0;

  void write_wide(VlWide<kWords>& dst, const VecData& src) {
    for (int w = 0; w < kWords; w++) {
      dst[w] = src.u32(w);
    }
  }

  VecData read_wide(const VlWide<kWords>& src) const {
    VecData out{};
    for (int w = 0; w < kWords; w++) {
      out.set_u32(w, src[w]);
    }
    return out;
  }

  void clear_inputs() {
    dut.flush_i           = 0;
    dut.req_valid_i       = 0;
    dut.req_is_fp_i       = 0;
    dut.req_is_wasm_i     = 0;
    dut.req_fp_fmt_i      = 0;
    dut.req_op_i          = 0;
    dut.req_form_i        = 0;
    dut.req_vsew_i        = 0;
    dut.req_vta_i         = 0;
    dut.req_vma_i         = 0;
    dut.req_vxrm_i        = 0;
    dut.req_frm_i         = 0;
    dut.req_vl_i          = 0;
    dut.req_vstart_i      = 0;
    dut.req_elem_base_i   = 0;
    dut.req_mask_en_i     = 0;
    dut.req_use_vrf_i     = 0;
    dut.req_vd_i          = 0;
    dut.req_vs1_i         = 0;
    dut.req_vs2_i         = 0;
    dut.req_scalar_i      = 0;
    dut.req_mask_i        = 0;
    dut.req_tag_i         = 0;
    dut.vrf_ext_wr_en_i   = 0;
    dut.vrf_ext_wr_addr_i = 0;
    dut.vrf_ext_rd_en_i   = 0;
    dut.vrf_ext_rd_addr_i = 0;
    dut.rsp_ready_i       = 1;
    VecData z{};
    write_wide(dut.req_vs2_data_i, z);
    write_wide(dut.req_vs1_data_i, z);
    write_wide(dut.req_vd_old_data_i, z);
    for (int w = 0; w < 4; w++) dut.vrf_ext_wr_data_i[w] = 0;
  }

  void tick() {
    dut.clk_i = 0;
    dut.eval();
    dut.clk_i = 1;
    dut.eval();
    dut.clk_i = 0;
    dut.eval();
    cycles++;
  }

  void reset() {
    clear_inputs();
    dut.rst_i = 1;
    for (int i = 0; i < 4; i++) tick();
    dut.rst_i = 0;
    tick();
  }

  void drive_req(const Req& r) {
    dut.req_valid_i     = 1;
    dut.req_is_fp_i     = r.is_fp ? 1 : 0;
    dut.req_is_wasm_i   = r.is_wasm ? 1 : 0;
    dut.req_fp_fmt_i    = r.fp_fmt;
    dut.req_op_i        = r.op;
    dut.req_form_i      = r.form;
    dut.req_vsew_i      = r.vsew;
    dut.req_vta_i       = r.vta ? 1 : 0;
    dut.req_vma_i       = r.vma ? 1 : 0;
    dut.req_vxrm_i      = r.vxrm;
    dut.req_frm_i       = r.frm;
    dut.req_vl_i        = r.vl;
    dut.req_vstart_i    = r.vstart;
    dut.req_elem_base_i = r.elem_base;
    dut.req_mask_en_i   = r.mask_en ? 1 : 0;
    dut.req_use_vrf_i   = r.use_vrf ? 1 : 0;
    dut.req_vd_i        = r.vd;
    dut.req_vs1_i       = r.vs1;
    dut.req_vs2_i       = r.vs2;
    dut.req_scalar_i    = r.scalar;
    dut.req_mask_i      = r.mask;
    dut.req_tag_i       = r.tag;
    write_wide(dut.req_vs2_data_i, r.vs2_data);
    write_wide(dut.req_vs1_data_i, r.vs1_data);
    write_wide(dut.req_vd_old_data_i, r.vd_old);
  }

  Rsp sample_rsp() const {
    Rsp o{};
    o.data      = read_wide(dut.rsp_data_o);
    o.mask      = static_cast<uint32_t>(dut.rsp_mask_o);
    o.is_mask   = dut.rsp_is_mask_o != 0;
    o.fflags    = static_cast<uint8_t>(dut.rsp_fflags_o);
    o.vxsat     = dut.rsp_vxsat_o != 0;
    o.illegal   = dut.rsp_illegal_o != 0;
    o.fp64_trap = dut.fp64_trap_o != 0;
    o.tag       = static_cast<uint8_t>(dut.rsp_tag_o);
    o.vd        = static_cast<uint8_t>(dut.rsp_vd_o);
    return o;
  }

  Rsp run_one(const Req& r, const char* name) {
    drive_req(r);
    dut.eval();
    int guard = 0;
    while (!dut.req_ready_o && guard < 500) {
      tick();
      guard++;
    }
    if (guard >= 500) {
      std::fprintf(stderr, "FAIL [%s]: timeout waiting for req_ready_o\n", name);
      errors++;
      return Rsp{};
    }
    tick();
    dut.req_valid_i = 0;
    dut.eval();

    guard = 0;
    while (!dut.rsp_valid_o && guard < 500) {
      tick();
      guard++;
    }
    if (guard >= 500) {
      std::fprintf(stderr, "FAIL [%s]: timeout waiting for rsp_valid_o\n", name);
      errors++;
      return Rsp{};
    }
    Rsp o = sample_rsp();
    tick();  // consume response
    return o;
  }

  void vrf_write128(uint8_t reg, uint64_t lo, uint64_t hi) {
    dut.vrf_ext_wr_en_i      = 1;
    dut.vrf_ext_wr_addr_i    = reg;
    dut.vrf_ext_wr_data_i[0] = static_cast<uint32_t>(lo);
    dut.vrf_ext_wr_data_i[1] = static_cast<uint32_t>(lo >> 32);
    dut.vrf_ext_wr_data_i[2] = static_cast<uint32_t>(hi);
    dut.vrf_ext_wr_data_i[3] = static_cast<uint32_t>(hi >> 32);
    tick();
    dut.vrf_ext_wr_en_i = 0;
  }

  std::array<uint64_t, 2> vrf_read128(uint8_t reg) {
    dut.vrf_ext_rd_en_i   = 1;
    dut.vrf_ext_rd_addr_i = reg;
    tick();
    dut.vrf_ext_rd_en_i = 0;
    dut.eval();
    uint64_t lo = static_cast<uint64_t>(dut.vrf_ext_rd_data_o[0]) |
                  (static_cast<uint64_t>(dut.vrf_ext_rd_data_o[1]) << 32);
    uint64_t hi = static_cast<uint64_t>(dut.vrf_ext_rd_data_o[2]) |
                  (static_cast<uint64_t>(dut.vrf_ext_rd_data_o[3]) << 32);
    return {lo, hi};
  }

  void expect_vec(const char* name, const VecData& got, const VecData& exp) {
    checks++;
    if (!(got == exp)) {
      errors++;
      std::fprintf(stderr, "FAIL [%s]: vector mismatch\n  got:", name);
      for (int i = kBytes - 1; i >= 0; i--) std::fprintf(stderr, "%02x", got.u8(i));
      std::fprintf(stderr, "\n  exp:");
      for (int i = kBytes - 1; i >= 0; i--) std::fprintf(stderr, "%02x", exp.u8(i));
      std::fprintf(stderr, "\n");
    }
  }

  void expect_u64(const char* name, uint64_t got, uint64_t exp) {
    checks++;
    if (got != exp) {
      errors++;
      std::fprintf(stderr, "FAIL [%s]: got=0x%016llx exp=0x%016llx\n",
                   name,
                   static_cast<unsigned long long>(got),
                   static_cast<unsigned long long>(exp));
    }
  }
};

// -----------------------------------------------------------------------------
// Suite 1: RVV 1.0 Integer SIMD (SEW=8/16/32/64: ALU, Shift, Logic, Cmp, Sat, Mul, MAC)
// -----------------------------------------------------------------------------
void test_rvv_int(Harness& h) {
  // SEW=8: vadd, vsub, vrsub, vmin, vmaxu, vsaddu, vsadd, vmul, vmacc, vnmsac, vmseq, vmslt
  {
    VecData a{}, b{}, c{};
    for (int i = 0; i < kBytes; i++) {
      a.set_u8(i, static_cast<uint8_t>((i * 23 + 17) & 0xFF));
      b.set_u8(i, static_cast<uint8_t>((i * 41 + 120) & 0xFF));
      c.set_u8(i, static_cast<uint8_t>((i * 7 + 3) & 0xFF));
    }
    a.set_u8(0, 0x7F); b.set_u8(0, 0x05);  // signed overflow
    a.set_u8(1, 0x80); b.set_u8(1, 0xFE);  // signed underflow
    a.set_u8(2, 0xFF); b.set_u8(2, 0x10);  // unsigned overflow

    // vadd.vv SEW=8
    Req r{};
    r.vsew = 0; r.vl = static_cast<uint8_t>(kBytes);
    r.op = VOP_ADD; r.vs2_data = a; r.vs1_data = b;
    VecData exp{};
    for (int i = 0; i < kBytes; i++) exp.set_u8(i, static_cast<uint8_t>(a.u8(i) + b.u8(i)));
    h.expect_vec("rvv_vadd_e8", h.run_one(r, "vadd_e8").data, exp);

    // vsub.vv SEW=8
    r.op = VOP_SUB;
    for (int i = 0; i < kBytes; i++) exp.set_u8(i, static_cast<uint8_t>(a.u8(i) - b.u8(i)));
    h.expect_vec("rvv_vsub_e8", h.run_one(r, "vsub_e8").data, exp);

    // vrsub.vx SEW=8
    r.op = VOP_RSUB; r.form = FORM_VX; r.scalar = 0x55;
    for (int i = 0; i < kBytes; i++) exp.set_u8(i, static_cast<uint8_t>(0x55 - a.u8(i)));
    h.expect_vec("rvv_vrsub_vx_e8", h.run_one(r, "vrsub_e8").data, exp);
    r.form = FORM_VV;

    // vmin.vv (signed) & vmaxu.vv (unsigned) SEW=8
    r.op = VOP_MIN;
    for (int i = 0; i < kBytes; i++) {
      int8_t sa = static_cast<int8_t>(a.u8(i));
      int8_t sb = static_cast<int8_t>(b.u8(i));
      exp.set_u8(i, static_cast<uint8_t>(sa < sb ? sa : sb));
    }
    h.expect_vec("rvv_vmin_e8", h.run_one(r, "vmin_e8").data, exp);

    r.op = VOP_MAXU;
    for (int i = 0; i < kBytes; i++) exp.set_u8(i, a.u8(i) > b.u8(i) ? a.u8(i) : b.u8(i));
    h.expect_vec("rvv_vmaxu_e8", h.run_one(r, "vmaxu_e8").data, exp);

    // vsaddu.vv SEW=8 + vxsat check
    r.op = VOP_SADDU;
    for (int i = 0; i < kBytes; i++) {
      uint32_t s = static_cast<uint32_t>(a.u8(i)) + static_cast<uint32_t>(b.u8(i));
      exp.set_u8(i, static_cast<uint8_t>(s > 255U ? 255U : s));
    }
    Rsp sat_rsp = h.run_one(r, "vsaddu_e8");
    h.expect_vec("rvv_vsaddu_e8", sat_rsp.data, exp);
    h.expect_u64("rvv_vsaddu_e8_sat", sat_rsp.vxsat ? 1 : 0, 1);

    // vsadd.vv SEW=8
    r.op = VOP_SADD;
    for (int i = 0; i < kBytes; i++) {
      int32_t s = static_cast<int32_t>(static_cast<int8_t>(a.u8(i))) +
                  static_cast<int32_t>(static_cast<int8_t>(b.u8(i)));
      if (s > 127) s = 127;
      if (s < -128) s = -128;
      exp.set_u8(i, static_cast<uint8_t>(s & 0xFF));
    }
    h.expect_vec("rvv_vsadd_e8", h.run_one(r, "vsadd_e8").data, exp);

    // vmul.vv, vmulh.vv, vmulhu.vv, vmulhsu.vv, vmacc.vv, vnmsac.vv SEW=8
    r.op = VOP_MUL; r.vd_old = c;
    for (int i = 0; i < kBytes; i++) exp.set_u8(i, static_cast<uint8_t>((a.u8(i) * b.u8(i)) & 0xFF));
    h.expect_vec("rvv_vmul_e8", h.run_one(r, "vmul_e8").data, exp);

    r.op = VOP_MULH;
    for (int i = 0; i < kBytes; i++) {
      int16_t p = static_cast<int16_t>(static_cast<int8_t>(a.u8(i))) *
                  static_cast<int16_t>(static_cast<int8_t>(b.u8(i)));
      exp.set_u8(i, static_cast<uint8_t>((p >> 8) & 0xFF));
    }
    h.expect_vec("rvv_vmulh_e8", h.run_one(r, "vmulh_e8").data, exp);

    r.op = VOP_MULHSU;
    for (int i = 0; i < kBytes; i++) {
      int16_t p = static_cast<int16_t>(static_cast<int8_t>(a.u8(i))) *
                  static_cast<int16_t>(b.u8(i));
      exp.set_u8(i, static_cast<uint8_t>((p >> 8) & 0xFF));
    }
    h.expect_vec("rvv_vmulhsu_e8", h.run_one(r, "vmulhsu_e8").data, exp);

    r.op = VOP_MACC;
    for (int i = 0; i < kBytes; i++) exp.set_u8(i, static_cast<uint8_t>(c.u8(i) + a.u8(i) * b.u8(i)));
    h.expect_vec("rvv_vmacc_e8", h.run_one(r, "vmacc_e8").data, exp);

    r.op = VOP_NMSAC;
    for (int i = 0; i < kBytes; i++) exp.set_u8(i, static_cast<uint8_t>(c.u8(i) - a.u8(i) * b.u8(i)));
    h.expect_vec("rvv_vnmsac_e8", h.run_one(r, "vnmsac_e8").data, exp);

    // vmslt.vv SEW=8 (mask output)
    r.op = VOP_MSLT; r.vd_old = VecData{};
    uint32_t exp_m = 0;
    for (int i = 0; i < kBytes; i++) {
      if (static_cast<int8_t>(a.u8(i)) < static_cast<int8_t>(b.u8(i))) exp_m |= (1U << i);
    }
    Rsp cr = h.run_one(r, "vmslt_e8");
    h.expect_u64("rvv_vmslt_e8_is_mask", cr.is_mask ? 1 : 0, 1);
    h.expect_u64("rvv_vmslt_e8_mask", cr.mask, exp_m);
  }

  // SEW=16 & SEW=32: shifts, logic, mul, mulh, mulhu, mulhsu, macc, nmsac, vaaddu
  {
    const int n16 = kLanes * 8;
    VecData a{}, b{}, c{};
    for (int i = 0; i < n16; i++) {
      a.set_u16(i, static_cast<uint16_t>(0x8003U + i * 0x1357U));
      b.set_u16(i, static_cast<uint16_t>(0x7005U + i * 0x2468U));
      c.set_u16(i, static_cast<uint16_t>(0x1111U + i * 0x0101U));
    }
    Req r{};
    r.vsew = 1; r.vl = static_cast<uint8_t>(n16);
    r.vs2_data = a; r.vs1_data = b; r.vd_old = c;

    // vsra.vv SEW=16
    r.op = VOP_SRA;
    VecData exp{};
    for (int i = 0; i < n16; i++) {
      int16_t sv = static_cast<int16_t>(a.u16(i));
      uint16_t sh = b.u16(i) & 15U;
      exp.set_u16(i, static_cast<uint16_t>(sv >> sh));
    }
    h.expect_vec("rvv_vsra_e16", h.run_one(r, "vsra_e16").data, exp);

    // vmacc.vv SEW=16
    r.op = VOP_MACC;
    for (int i = 0; i < n16; i++) exp.set_u16(i, static_cast<uint16_t>(c.u16(i) + a.u16(i) * b.u16(i)));
    h.expect_vec("rvv_vmacc_e16", h.run_one(r, "vmacc_e16").data, exp);
  }

  // SEW=32: full 32x32->64 vmul/vmulh/vmulhu/vmulhsu/vmacc/vnmsac/vsll/vsrl/vsra
  {
    const int n32 = kLanes * 4;
    VecData a{}, b{}, c{};
    const uint32_t av[8] = {0x80000001U, 0x7FFFFFFFU, 0xDEADBEEFU, 0x12345678U,
                            0xFFFFFFFFU, 0x00010001U, 0xCAFEBABEU, 0x55AA55AAU};
    const uint32_t bv[8] = {0x7FFFFFFEU, 0x80000003U, 0x01020304U, 0xFEDCBA98U,
                            0x00000007U, 0xFFFF0003U, 0x0000001FU, 0x80000000U};
    for (int i = 0; i < n32; i++) {
      a.set_u32(i, av[i]);
      b.set_u32(i, bv[i]);
      c.set_u32(i, 0x10203040U + static_cast<uint32_t>(i) * 0x01010101U);
    }
    Req r{};
    r.vsew = 2; r.vl = static_cast<uint8_t>(n32);
    r.vs2_data = a; r.vs1_data = b; r.vd_old = c;

    VecData exp{};
    r.op = VOP_MUL;
    for (int i = 0; i < n32; i++) exp.set_u32(i, a.u32(i) * b.u32(i));
    h.expect_vec("rvv_vmul_e32", h.run_one(r, "vmul_e32").data, exp);

    r.op = VOP_MULH;
    for (int i = 0; i < n32; i++) {
      int64_t p = static_cast<int64_t>(static_cast<int32_t>(a.u32(i))) *
                  static_cast<int64_t>(static_cast<int32_t>(b.u32(i)));
      exp.set_u32(i, static_cast<uint32_t>(static_cast<uint64_t>(p) >> 32));
    }
    h.expect_vec("rvv_vmulh_e32", h.run_one(r, "vmulh_e32").data, exp);

    r.op = VOP_MULHU;
    for (int i = 0; i < n32; i++) {
      uint64_t p = static_cast<uint64_t>(a.u32(i)) * static_cast<uint64_t>(b.u32(i));
      exp.set_u32(i, static_cast<uint32_t>(p >> 32));
    }
    h.expect_vec("rvv_vmulhu_e32", h.run_one(r, "vmulhu_e32").data, exp);

    r.op = VOP_MULHSU;
    for (int i = 0; i < n32; i++) {
      __int128 p = static_cast<__int128>(static_cast<int32_t>(a.u32(i))) *
                   static_cast<__int128>(static_cast<uint32_t>(b.u32(i)));
      exp.set_u32(i, static_cast<uint32_t>(static_cast<unsigned __int128>(p) >> 32));
    }
    h.expect_vec("rvv_vmulhsu_e32", h.run_one(r, "vmulhsu_e32").data, exp);

    r.op = VOP_MACC;
    for (int i = 0; i < n32; i++) exp.set_u32(i, c.u32(i) + a.u32(i) * b.u32(i));
    h.expect_vec("rvv_vmacc_e32", h.run_one(r, "vmacc_e32").data, exp);

    r.op = VOP_NMSAC;
    for (int i = 0; i < n32; i++) exp.set_u32(i, c.u32(i) - a.u32(i) * b.u32(i));
    h.expect_vec("rvv_vnmsac_e32", h.run_one(r, "vnmsac_e32").data, exp);

    r.op = VOP_SLL;
    for (int i = 0; i < n32; i++) exp.set_u32(i, a.u32(i) << (b.u32(i) & 31U));
    h.expect_vec("rvv_vsll_e32", h.run_one(r, "vsll_e32").data, exp);

    r.op = VOP_SRL;
    for (int i = 0; i < n32; i++) exp.set_u32(i, a.u32(i) >> (b.u32(i) & 31U));
    h.expect_vec("rvv_vsrl_e32", h.run_one(r, "vsrl_e32").data, exp);

    // Bitwise: vand, vor, vxor, vnot; Comparisons: vmseq, vmsne, vmsltu, vmsleu, vmsle, vmsgtu, vmsgt
    r.op = VOP_AND;
    for (int i = 0; i < n32; i++) exp.set_u32(i, a.u32(i) & b.u32(i));
    h.expect_vec("rvv_vand_e32", h.run_one(r, "vand_e32").data, exp);

    r.op = VOP_OR;
    for (int i = 0; i < n32; i++) exp.set_u32(i, a.u32(i) | b.u32(i));
    h.expect_vec("rvv_vor_e32", h.run_one(r, "vor_e32").data, exp);

    r.op = VOP_XOR;
    for (int i = 0; i < n32; i++) exp.set_u32(i, a.u32(i) ^ b.u32(i));
    h.expect_vec("rvv_vxor_e32", h.run_one(r, "vxor_e32").data, exp);

    r.op = VOP_NOT;
    for (int i = 0; i < n32; i++) exp.set_u32(i, ~a.u32(i));
    h.expect_vec("rvv_vnot_e32", h.run_one(r, "vnot_e32").data, exp);

    r.op = VOP_MINU;
    for (int i = 0; i < n32; i++) exp.set_u32(i, a.u32(i) < b.u32(i) ? a.u32(i) : b.u32(i));
    h.expect_vec("rvv_vminu_e32", h.run_one(r, "vminu_e32").data, exp);

    r.op = VOP_MAX;
    for (int i = 0; i < n32; i++) {
      int32_t sa = static_cast<int32_t>(a.u32(i)), sb = static_cast<int32_t>(b.u32(i));
      exp.set_u32(i, static_cast<uint32_t>(sa > sb ? sa : sb));
    }
    h.expect_vec("rvv_vmax_e32", h.run_one(r, "vmax_e32").data, exp);

    // vmadd, vnmsub, vssubu, vssub, vaaddu, vaadd, vasubu, vasub, vneg, vmerge
    r.op = VOP_MADD;
    for (int i = 0; i < n32; i++) exp.set_u32(i, b.u32(i) * c.u32(i) + a.u32(i));
    h.expect_vec("rvv_vmadd_e32", h.run_one(r, "vmadd_e32").data, exp);

    r.op = VOP_NMSUB;
    for (int i = 0; i < n32; i++) exp.set_u32(i, a.u32(i) - b.u32(i) * c.u32(i));
    h.expect_vec("rvv_vnmsub_e32", h.run_one(r, "vnmsub_e32").data, exp);

    r.op = VOP_NEG;
    for (int i = 0; i < n32; i++) exp.set_u32(i, static_cast<uint32_t>(0U - a.u32(i)));
    h.expect_vec("rvv_vneg_e32", h.run_one(r, "vneg_e32").data, exp);

    r.op = VOP_SSUBU;
    for (int i = 0; i < n32; i++) exp.set_u32(i, a.u32(i) < b.u32(i) ? 0U : (a.u32(i) - b.u32(i)));
    h.expect_vec("rvv_vssubu_e32", h.run_one(r, "vssubu_e32").data, exp);

    r.op = VOP_SSUB;
    for (int i = 0; i < n32; i++) {
      int64_t d = static_cast<int64_t>(static_cast<int32_t>(a.u32(i))) -
                  static_cast<int64_t>(static_cast<int32_t>(b.u32(i)));
      if (d > 0x7FFFFFFFLL) d = 0x7FFFFFFFLL;
      if (d < -0x80000000LL) d = -0x80000000LL;
      exp.set_u32(i, static_cast<uint32_t>(d));
    }
    h.expect_vec("rvv_vssub_e32", h.run_one(r, "vssub_e32").data, exp);

    r.vxrm = 2;  // RDN (floor((a +/- b)/2))
    r.op = VOP_AADDU;
    for (int i = 0; i < n32; i++) exp.set_u32(i, static_cast<uint32_t>((static_cast<uint64_t>(a.u32(i)) + b.u32(i)) >> 1));
    h.expect_vec("rvv_vaaddu_e32", h.run_one(r, "vaaddu_e32").data, exp);

    r.op = VOP_AADD;
    for (int i = 0; i < n32; i++) {
      int64_t s = static_cast<int64_t>(static_cast<int32_t>(a.u32(i))) +
                  static_cast<int64_t>(static_cast<int32_t>(b.u32(i)));
      exp.set_u32(i, static_cast<uint32_t>(s >> 1));
    }
    h.expect_vec("rvv_vaadd_e32", h.run_one(r, "vaadd_e32").data, exp);

    r.op = VOP_ASUBU;
    for (int i = 0; i < n32; i++) {
      int64_t d = static_cast<int64_t>(a.u32(i)) - static_cast<int64_t>(b.u32(i));
      exp.set_u32(i, static_cast<uint32_t>(d >> 1));
    }
    h.expect_vec("rvv_vasubu_e32", h.run_one(r, "vasubu_e32").data, exp);

    r.op = VOP_ASUB;
    for (int i = 0; i < n32; i++) {
      int64_t d = static_cast<int64_t>(static_cast<int32_t>(a.u32(i))) -
                  static_cast<int64_t>(static_cast<int32_t>(b.u32(i)));
      exp.set_u32(i, static_cast<uint32_t>(d >> 1));
    }
    h.expect_vec("rvv_vasub_e32", h.run_one(r, "vasub_e32").data, exp);
    r.vxrm = 0;

    // vmerge.vvm (mask selects vs1 where 1, vs2 where 0)
    r.op = VOP_MERGE; r.mask_en = true;
    uint32_t mm = 0;
    for (int ln = 0; ln < kLanes; ln++) mm |= (0x5U << (ln * 16));
    r.mask = mm;
    for (int i = 0; i < n32; i++) {
      bool sel = ((mm >> ((i / 4) * 16 + (i % 4))) & 1U) != 0;
      exp.set_u32(i, sel ? b.u32(i) : a.u32(i));
    }
    h.expect_vec("rvv_vmerge_e32", h.run_one(r, "vmerge_e32").data, exp);
    r.mask_en = false;

    // All remaining integer compares (vmseq, vmsne, vmsltu, vmsleu, vmsle, vmsgtu, vmsgt)
    const uint8_t cmp_ops[7] = {VOP_MSEQ, VOP_MSNE, VOP_MSLTU, VOP_MSLEU, VOP_MSLE, VOP_MSGTU, VOP_MSGT};
    r.vd_old = VecData{};
    for (uint8_t cop : cmp_ops) {
      r.op = cop;
      uint32_t em = 0;
      for (int i = 0; i < n32; i++) {
        uint32_t ua = a.u32(i), ub = b.u32(i);
        int32_t sa = static_cast<int32_t>(ua), sb = static_cast<int32_t>(ub);
        bool bit = false;
        if (cop == VOP_MSEQ)  bit = (ua == ub);
        if (cop == VOP_MSNE)  bit = (ua != ub);
        if (cop == VOP_MSLTU) bit = (ua < ub);
        if (cop == VOP_MSLEU) bit = (ua <= ub);
        if (cop == VOP_MSLE)  bit = (sa <= sb);
        if (cop == VOP_MSGTU) bit = (ua > ub);
        if (cop == VOP_MSGT)  bit = (sa > sb);
        if (bit) em |= (1U << ((i / 4) * 16 + (i % 4)));
      }
      h.expect_u64("rvv_cmp_e32", h.run_one(r, "cmp_e32").mask, em);
    }
  }

  // SEW=64: full 64x64->128 vmul/vmulh/vmulhu/vmulhsu/vmacc/vnmsac/vadd/vsub/vsra
  {
    const int n64 = kLanes * 2;
    VecData a{}, b{}, c{};
    const uint64_t av[4] = {0x8000000012345679ULL, 0x7FFFFFFFEDCBA987ULL,
                            0xDEADBEEFCAFEBABEULL, 0x0000000100000003ULL};
    const uint64_t bv[4] = {0x7FFFFFFFFFFFFFFFULL, 0x8000000000000005ULL,
                            0x0123456789ABCDEFULL, 0xFFFFFFFFFFFFFFFDU};
    for (int i = 0; i < n64; i++) {
      a.set_u64(i, av[i]);
      b.set_u64(i, bv[i]);
      c.set_u64(i, 0x1122334455667788ULL + static_cast<uint64_t>(i));
    }
    Req r{};
    r.vsew = 3; r.vl = static_cast<uint8_t>(n64);
    r.vs2_data = a; r.vs1_data = b; r.vd_old = c;

    VecData exp{};
    r.op = VOP_MUL;
    for (int i = 0; i < n64; i++) exp.set_u64(i, a.u64(i) * b.u64(i));
    h.expect_vec("rvv_vmul_e64", h.run_one(r, "vmul_e64").data, exp);

    r.op = VOP_MULH;
    for (int i = 0; i < n64; i++) {
      __int128 p = static_cast<__int128>(static_cast<int64_t>(a.u64(i))) *
                   static_cast<__int128>(static_cast<int64_t>(b.u64(i)));
      exp.set_u64(i, static_cast<uint64_t>(static_cast<unsigned __int128>(p) >> 64));
    }
    h.expect_vec("rvv_vmulh_e64", h.run_one(r, "vmulh_e64").data, exp);

    r.op = VOP_MULHU;
    for (int i = 0; i < n64; i++) {
      unsigned __int128 p = static_cast<unsigned __int128>(a.u64(i)) *
                            static_cast<unsigned __int128>(b.u64(i));
      exp.set_u64(i, static_cast<uint64_t>(p >> 64));
    }
    h.expect_vec("rvv_vmulhu_e64", h.run_one(r, "vmulhu_e64").data, exp);

    r.op = VOP_MULHSU;
    for (int i = 0; i < n64; i++) {
      __int128 p = static_cast<__int128>(static_cast<int64_t>(a.u64(i))) *
                   static_cast<__int128>(static_cast<unsigned __int128>(b.u64(i)));
      exp.set_u64(i, static_cast<uint64_t>(static_cast<unsigned __int128>(p) >> 64));
    }
    h.expect_vec("rvv_vmulhsu_e64", h.run_one(r, "vmulhsu_e64").data, exp);

    r.op = VOP_MACC;
    for (int i = 0; i < n64; i++) exp.set_u64(i, c.u64(i) + a.u64(i) * b.u64(i));
    h.expect_vec("rvv_vmacc_e64", h.run_one(r, "vmacc_e64").data, exp);

    r.op = VOP_NMSAC;
    for (int i = 0; i < n64; i++) exp.set_u64(i, c.u64(i) - a.u64(i) * b.u64(i));
    h.expect_vec("rvv_vnmsac_e64", h.run_one(r, "vnmsac_e64").data, exp);
  }
}

// -----------------------------------------------------------------------------
// Suite 2: RVV 1.0 Zvbb Vector Bitmanip (SEW=8/16/32/64)
// -----------------------------------------------------------------------------
void test_rvv_zvbb(Harness& h) {
  for (int sew = 0; sew < 4; sew++) {
    const int bits  = 8 << sew;
    const int bytes = 1 << sew;
    const int nelem = kBytes / bytes;
    VecData a{}, sh{};
    for (int i = 0; i < kBytes; i++) {
      a.set_u8(i, static_cast<uint8_t>((i == 0 || i == bytes) ? 0x00 : ((i * 37 + 0xA5) & 0xFF)));
      sh.set_u8(i, static_cast<uint8_t>((i * 5 + 3) & 0x3F));
    }
    // Guarantee an all-zero element 0 for CLZ/CTZ/CPOP edge test
    for (int j = 0; j < bytes; j++) a.set_u8(j, 0);

    Req r{};
    r.vsew = static_cast<uint8_t>(sew);
    r.vl   = static_cast<uint8_t>(nelem);
    r.vs2_data = a;
    r.vs1_data = sh;

    auto read_e = [&](const VecData& v, int idx) -> uint64_t {
      if (sew == 0) return v.u8(idx);
      if (sew == 1) return v.u16(idx);
      if (sew == 2) return v.u32(idx);
      return v.u64(idx);
    };
    auto write_e = [&](VecData& v, int idx, uint64_t val) {
      if (sew == 0) v.set_u8(idx, static_cast<uint8_t>(val));
      else if (sew == 1) v.set_u16(idx, static_cast<uint16_t>(val));
      else if (sew == 2) v.set_u32(idx, static_cast<uint32_t>(val));
      else v.set_u64(idx, val);
    };
    const uint64_t mask = (bits == 64) ? ~0ULL : ((1ULL << bits) - 1ULL);

    VecData exp{};
    // vrol
    r.op = VOP_ROL;
    for (int e = 0; e < nelem; e++) {
      uint64_t v = read_e(a, e);
      int s = static_cast<int>(read_e(sh, e) & static_cast<uint64_t>(bits - 1));
      uint64_t o = (s == 0) ? v : (((v << s) | (v >> (bits - s))) & mask);
      write_e(exp, e, o);
    }
    h.expect_vec("zvbb_vrol", h.run_one(r, "vrol").data, exp);

    // vror
    r.op = VOP_ROR;
    for (int e = 0; e < nelem; e++) {
      uint64_t v = read_e(a, e);
      int s = static_cast<int>(read_e(sh, e) & static_cast<uint64_t>(bits - 1));
      uint64_t o = (s == 0) ? v : (((v >> s) | (v << (bits - s))) & mask);
      write_e(exp, e, o);
    }
    h.expect_vec("zvbb_vror", h.run_one(r, "vror").data, exp);

    // vbrev
    r.op = VOP_BREV;
    for (int e = 0; e < nelem; e++) write_e(exp, e, bitrev_n(read_e(a, e), bits));
    h.expect_vec("zvbb_vbrev", h.run_one(r, "vbrev").data, exp);

    // vbrev8
    r.op = VOP_BREV8;
    for (int b = 0; b < kBytes; b++) exp.set_u8(b, bitrev8(a.u8(b)));
    h.expect_vec("zvbb_vbrev8", h.run_one(r, "vbrev8").data, exp);

    // vrev8
    r.op = VOP_REV8;
    for (int e = 0; e < nelem; e++) write_e(exp, e, byterev_n(read_e(a, e), bytes));
    h.expect_vec("zvbb_vrev8", h.run_one(r, "vrev8").data, exp);

    // vclz
    r.op = VOP_CLZ;
    for (int e = 0; e < nelem; e++) write_e(exp, e, static_cast<uint64_t>(clz_n(read_e(a, e), bits)));
    h.expect_vec("zvbb_vclz", h.run_one(r, "vclz").data, exp);

    // vctz
    r.op = VOP_CTZ;
    for (int e = 0; e < nelem; e++) write_e(exp, e, static_cast<uint64_t>(ctz_n(read_e(a, e), bits)));
    h.expect_vec("zvbb_vctz", h.run_one(r, "vctz").data, exp);

    // vcpop
    r.op = VOP_CPOP;
    for (int e = 0; e < nelem; e++) write_e(exp, e, static_cast<uint64_t>(popc_n(read_e(a, e), bits)));
    h.expect_vec("zvbb_vcpop", h.run_one(r, "vcpop").data, exp);

    // vandn
    r.op = VOP_ANDN;
    for (int e = 0; e < nelem; e++) write_e(exp, e, (read_e(a, e) & (~read_e(sh, e))) & mask);
    h.expect_vec("zvbb_vandn", h.run_one(r, "vandn").data, exp);
  }
}

// -----------------------------------------------------------------------------
// Suite 3: FP64 (MODE=1 Bit-Exact Split / MODE=0 Trap), Native FP32/FP16/BF16
//          FMA + Shared 1x/Lane FDS (DIV/RDIV/SQRT/CVT/CLASS/REC7/RSQRT7)
// -----------------------------------------------------------------------------
void test_rvv_fp(Harness& h) {
  // 3a. FP64 (`SEW=64`, `FP_FMT_D`, widening FP32->FP64, narrowing FP64->FP32/ROD)
  if constexpr (kFp64Mode == 1) {
    const int n64 = kLanes * 2;
    VecData a{}, b{}, c{};
    const double av[4] = {1.5, -3.25, 16.0, 2.25};
    const double bv[4] = {2.5, 4.0, 0.5, -1.5};
    const double cv[4] = {0.75, 10.0, 1.0, 3.375};
    for (int i = 0; i < n64; i++) {
      a.set_u64(i, f64_to_bits(av[i]));
      b.set_u64(i, f64_to_bits(bv[i]));
      c.set_u64(i, f64_to_bits(cv[i]));
    }
    Req r{};
    r.is_fp = true; r.fp_fmt = FP_FMT_D; r.vsew = 3; r.vl = static_cast<uint8_t>(n64);
    r.vs2_data = a; r.vs1_data = b; r.vd_old = c;

    VecData exp{};
    r.op = VFOP_ADD;
    for (int i = 0; i < n64; i++) exp.set_u64(i, f64_to_bits(av[i] + bv[i]));
    Rsp r_add = h.run_one(r, "fp64_vfadd");
    h.expect_vec("fp64_vfadd", r_add.data, exp);
    h.expect_u64("fp64_vfadd_notrap", r_add.fp64_trap ? 1 : 0, 0);

    r.op = VFOP_MACC;  // vs1*vs2 + vd
    for (int i = 0; i < n64; i++) exp.set_u64(i, f64_to_bits(std::fma(bv[i], av[i], cv[i])));
    h.expect_vec("fp64_vfmacc", h.run_one(r, "fp64_vfmacc").data, exp);

    r.op = VFOP_DIV;  // vs2 / vs1
    for (int i = 0; i < n64; i++) exp.set_u64(i, f64_to_bits(av[i] / bv[i]));
    h.expect_vec("fp64_vfdiv", h.run_one(r, "fp64_vfdiv").data, exp);

    // vfsqrt on positive values
    VecData sq_in{};
    const double sv[4] = {4.0, 9.0, 16.0, 2.25};
    for (int i = 0; i < n64; i++) {
      sq_in.set_u64(i, f64_to_bits(sv[i]));
      exp.set_u64(i, f64_to_bits(std::sqrt(sv[i])));
    }
    r.op = VFOP_SQRT; r.vs2_data = sq_in;
    h.expect_vec("fp64_vfsqrt", h.run_one(r, "fp64_vfsqrt").data, exp);

    // vmflt: vs2 < vs1 + vfsub, vfrsub, vfmul, vfmin, vfmax, vfsgnj*, vfnmacc, vfmsac, vfmadd, vfcvt, vfclass, vmfeq..vmfge
    r.vs2_data = a;
    r.op = VFOP_SUB;
    for (int i = 0; i < n64; i++) exp.set_u64(i, f64_to_bits(av[i] - bv[i]));
    h.expect_vec("fp64_vfsub", h.run_one(r, "fp64_vfsub").data, exp);

    r.op = VFOP_RSUB;
    for (int i = 0; i < n64; i++) exp.set_u64(i, f64_to_bits(bv[i] - av[i]));
    h.expect_vec("fp64_vfrsub", h.run_one(r, "fp64_vfrsub").data, exp);

    r.op = VFOP_MUL;
    for (int i = 0; i < n64; i++) exp.set_u64(i, f64_to_bits(av[i] * bv[i]));
    h.expect_vec("fp64_vfmul", h.run_one(r, "fp64_vfmul").data, exp);

    r.op = VFOP_MIN;
    for (int i = 0; i < n64; i++) exp.set_u64(i, f64_to_bits(av[i] < bv[i] ? av[i] : bv[i]));
    h.expect_vec("fp64_vfmin", h.run_one(r, "fp64_vfmin").data, exp);

    r.op = VFOP_MAX;
    for (int i = 0; i < n64; i++) exp.set_u64(i, f64_to_bits(av[i] > bv[i] ? av[i] : bv[i]));
    h.expect_vec("fp64_vfmax", h.run_one(r, "fp64_vfmax").data, exp);

    r.op = VFOP_SGNJ;
    for (int i = 0; i < n64; i++) exp.set_u64(i, (f64_to_bits(av[i]) & ~(1ULL << 63)) | (f64_to_bits(bv[i]) & (1ULL << 63)));
    h.expect_vec("fp64_vfsgnj", h.run_one(r, "fp64_vfsgnj").data, exp);

    r.op = VFOP_SGNJN;
    for (int i = 0; i < n64; i++) exp.set_u64(i, (f64_to_bits(av[i]) & ~(1ULL << 63)) | ((~f64_to_bits(bv[i])) & (1ULL << 63)));
    h.expect_vec("fp64_vfsgnjn", h.run_one(r, "fp64_vfsgnjn").data, exp);

    r.op = VFOP_SGNJX;
    for (int i = 0; i < n64; i++) exp.set_u64(i, f64_to_bits(av[i]) ^ (f64_to_bits(bv[i]) & (1ULL << 63)));
    h.expect_vec("fp64_vfsgnjx", h.run_one(r, "fp64_vfsgnjx").data, exp);

    r.op = VFOP_NMACC;
    for (int i = 0; i < n64; i++) exp.set_u64(i, f64_to_bits(std::fma(-bv[i], av[i], -cv[i])));
    h.expect_vec("fp64_vfnmacc", h.run_one(r, "fp64_vfnmacc").data, exp);

    r.op = VFOP_MSAC;
    for (int i = 0; i < n64; i++) exp.set_u64(i, f64_to_bits(std::fma(bv[i], av[i], -cv[i])));
    h.expect_vec("fp64_vfmsac", h.run_one(r, "fp64_vfmsac").data, exp);

    r.op = VFOP_MADD;
    for (int i = 0; i < n64; i++) exp.set_u64(i, f64_to_bits(std::fma(bv[i], cv[i], av[i])));
    h.expect_vec("fp64_vfmadd", h.run_one(r, "fp64_vfmadd").data, exp);

    // vfcvt.x.f / vfcvt.f.x / vfclass
    VecData cvt_in{};
    for (int i = 0; i < n64; i++) cvt_in.set_u64(i, f64_to_bits(static_cast<double>((i & 1) ? -(i + 3) : (i + 5))));
    r.op = VFOP_CVT_X_F; r.vs2_data = cvt_in;
    for (int i = 0; i < n64; i++) exp.set_u64(i, static_cast<uint64_t>(static_cast<int64_t>((i & 1) ? -(i + 3) : (i + 5))));
    Rsp cvt_i = h.run_one(r, "fp64_cvt_x_f");
    h.expect_vec("fp64_cvt_x_f", cvt_i.data, exp);
    h.expect_u64("fp64_cvt_x_f_nx", (cvt_i.fflags & FL_NX) ? 1 : 0, 0);

    r.op = VFOP_CVT_F_X; r.vs2_data = cvt_i.data;
    h.expect_vec("fp64_cvt_f_x", h.run_one(r, "fp64_cvt_f_x").data, cvt_in);

    r.op = VFOP_CLASS; r.vs2_data = a;
    for (int i = 0; i < n64; i++) exp.set_u64(i, (av[i] < 0.0) ? (1ULL << 1) : (1ULL << 6));
    h.expect_vec("fp64_vfclass", h.run_one(r, "fp64_vfclass").data, exp);

    // All 6 FP64 compares
    r.vs2_data = a; r.vd_old = VecData{};
    const uint8_t fcmp_ops[6] = {VFOP_MFEQ, VFOP_MFNE, VFOP_MFLT, VFOP_MFLE, VFOP_MFGT, VFOP_MFGE};
    for (uint8_t fop : fcmp_ops) {
      r.op = fop;
      uint32_t exp_m = 0;
      for (int i = 0; i < n64; i++) {
        bool bit = false;
        if (fop == VFOP_MFEQ) bit = (av[i] == bv[i]);
        if (fop == VFOP_MFNE) bit = (av[i] != bv[i]);
        if (fop == VFOP_MFLT) bit = (av[i] <  bv[i]);
        if (fop == VFOP_MFLE) bit = (av[i] <= bv[i]);
        if (fop == VFOP_MFGT) bit = (av[i] >  bv[i]);
        if (fop == VFOP_MFGE) bit = (av[i] >= bv[i]);
        if (bit) exp_m |= (1U << ((i / 2) * 16 + (i % 2)));
      }
      h.expect_u64("fp64_cmp_mask", h.run_one(r, "fp64_cmp").mask, exp_m);
    }

    // Widening FP32->FP64 vfwadd & vfwcvt & Narrowing FP64->FP32 vfncvt / vfncvt.rod
    VecData fa32{}, fb32{}, exp_wf{}, exp_wcvt{}, exp_ncvt{}, exp_rod{}, rod_in{};
    for (int ln = 0; ln < kLanes; ln++) {
      for (int f = 0; f < 2; f++) {
        float x = 1.5f + static_cast<float>(ln * 2 + f);
        float y = -0.25f * static_cast<float>(f + 1);
        fa32.set_u32(ln * 4 + f, f32_to_bits(x));
        fb32.set_u32(ln * 4 + f, f32_to_bits(y));
        exp_wf.set_u64(ln * 2 + f, f64_to_bits(static_cast<double>(x) + static_cast<double>(y)));
        exp_wcvt.set_u64(ln * 2 + f, f64_to_bits(static_cast<double>(x)));
        exp_ncvt.set_u32(ln * 4 + f, f32_to_bits(static_cast<float>(av[ln * 2 + f])));
        // 1.0 + 2^-30 -> ROD must force LSB=1 (0x3F800001)
        rod_in.set_u64(ln * 2 + f, f64_to_bits(1.0 + std::ldexp(1.0, -30)));
        exp_rod.set_u32(ln * 4 + f, 0x3F800001U);
      }
    }
    r.op = VFOP_WFADD; r.fp_fmt = FP_FMT_S; r.vsew = 2; r.vs2_data = fa32; r.vs1_data = fb32;
    h.expect_vec("fp32_to_fp64_vfwadd", h.run_one(r, "vfwadd_s_d").data, exp_wf);

    r.op = VFOP_WCVT_FF; r.fp_fmt = FP_FMT_S; r.vsew = 2; r.vs2_data = fa32;
    h.expect_vec("fp32_to_fp64_wcvt", h.run_one(r, "wcvt_s_d").data, exp_wcvt);

    r.op = VFOP_NCVT_FF; r.fp_fmt = FP_FMT_S; r.vsew = 2; r.vs2_data = a; r.vd_old = VecData{};
    h.expect_vec("fp64_to_fp32_ncvt", h.run_one(r, "ncvt_d_s").data, exp_ncvt);

    r.op = VFOP_NCVT_ROD; r.fp_fmt = FP_FMT_S; r.vsew = 2; r.vs2_data = rod_in; r.vd_old = VecData{};
    Rsp rod_r = h.run_one(r, "ncvt_rod_d_s");
    h.expect_vec("fp64_to_fp32_ncvt_rod", rod_r.data, exp_rod);
    h.expect_u64("fp64_to_fp32_ncvt_rod_nx", (rod_r.fflags & FL_NX) ? 1 : 0, 1);
    (void)bits_to_f64(exp_wf.u64(0));
  } else {
    // VEC_FP64_MODE == 0 (TRAP): EVERY SEW=64 FP op MUST assert fp64_trap_o & rsp_illegal_o & fflags=0!
    struct TrapCase { const char* name; uint8_t op; uint8_t fmt; uint8_t sew; };
    const TrapCase tcases[] = {
        {"trap_fp64_add",      VFOP_ADD,      FP_FMT_D, 3},
        {"trap_fp64_macc",     VFOP_MACC,     FP_FMT_D, 3},
        {"trap_fp64_div",      VFOP_DIV,      FP_FMT_D, 3},
        {"trap_fp64_sqrt",     VFOP_SQRT,     FP_FMT_D, 3},
        {"trap_fp64_abs",      VFOP_ABS,      FP_FMT_D, 3},
        {"trap_fp64_neg",      VFOP_NEG,      FP_FMT_D, 3},
        {"trap_fp64_wfadd",    VFOP_WFADD,    FP_FMT_S, 2},
        {"trap_fp64_wfmacc",   VFOP_WFMACC,   FP_FMT_S, 2},
        {"trap_fp64_wcvt_sd",  VFOP_WCVT_FF,  FP_FMT_S, 2},
        {"trap_fp64_ncvt_ds",  VFOP_NCVT_FF,  FP_FMT_S, 2},
        {"trap_fp64_ncvt_rod", VFOP_NCVT_ROD, FP_FMT_S, 2},
    };
    for (const auto& tc : tcases) {
      Req rt{};
      rt.is_fp  = true;
      rt.op     = tc.op;
      rt.fp_fmt = tc.fmt;
      rt.vsew   = tc.sew;
      rt.vl     = static_cast<uint8_t>(kLanes * 2);
      rt.tag    = 0x5A;
      Rsp o     = h.run_one(rt, tc.name);
      h.expect_u64(tc.name, o.fp64_trap ? 1 : 0, 1);
      h.expect_u64("trap_illegal", o.illegal ? 1 : 0, 1);
      h.expect_u64("trap_fflags_zero", o.fflags, 0);
      h.expect_u64("trap_tag", o.tag, 0x5A);
    }
    (void)bits_to_f64(f64_to_bits(1.0));
  }

  // 3b. Native 4x/lane FP32 (II=1.00 FMA/ADD/MUL/MIN/MAX/SGNJ/CMP) + Shared 1x/lane FDS (DIV/RDIV/SQRT/CVT/CLASS/REC7/RSQRT7)
  {
    const int n32 = kLanes * 4;
    VecData a{}, b{}, c{};
    const float av[8] = {1.25f, -2.5f, 3.0f, 0.5f, 4.5f, -1.75f, 8.0f, 0.125f};
    const float bv[8] = {2.0f, 3.5f, -1.5f, 6.0f, -0.5f, 2.0f, 0.25f, 16.0f};
    const float cv[8] = {0.5f, 1.0f, 4.5f, -3.0f, 2.25f, 3.5f, 1.0f, -2.0f};
    for (int i = 0; i < n32; i++) {
      a.set_u32(i, f32_to_bits(av[i]));
      b.set_u32(i, f32_to_bits(bv[i]));
      c.set_u32(i, f32_to_bits(cv[i]));
    }
    Req r{};
    r.is_fp = true; r.fp_fmt = FP_FMT_S; r.vsew = 2; r.vl = static_cast<uint8_t>(n32);
    r.vs2_data = a; r.vs1_data = b; r.vd_old = c;

    VecData exp{};
    r.op = VFOP_ADD;
    for (int i = 0; i < n32; i++) exp.set_u32(i, f32_to_bits(av[i] + bv[i]));
    Rsp f32_add_r = h.run_one(r, "fp32_vfadd");
    h.expect_vec("fp32_vfadd", f32_add_r.data, exp);
    h.expect_u64("fp32_vfadd_notrap", f32_add_r.fp64_trap ? 1 : 0, 0);

    r.op = VFOP_MACC;
    for (int i = 0; i < n32; i++) exp.set_u32(i, f32_to_bits(std::fmaf(bv[i], av[i], cv[i])));
    h.expect_vec("fp32_vfmacc", h.run_one(r, "fp32_vfmacc").data, exp);

    r.op = VFOP_NMSAC;  // -(vs1*vs2) + vd
    for (int i = 0; i < n32; i++) exp.set_u32(i, f32_to_bits(std::fmaf(-bv[i], av[i], cv[i])));
    h.expect_vec("fp32_vfnmsac", h.run_one(r, "fp32_vfnmsac").data, exp);

    r.op = VFOP_MIN;
    for (int i = 0; i < n32; i++) exp.set_u32(i, f32_to_bits(av[i] < bv[i] ? av[i] : bv[i]));
    h.expect_vec("fp32_vfmin", h.run_one(r, "fp32_vfmin").data, exp);

    r.op = VFOP_MAX;
    for (int i = 0; i < n32; i++) exp.set_u32(i, f32_to_bits(av[i] > bv[i] ? av[i] : bv[i]));
    h.expect_vec("fp32_vfmax", h.run_one(r, "fp32_vfmax").data, exp);

    // Shared 1x/lane FDS ops on FP32: DIV, RDIV, SQRT, CVT_X_F, CVT_RTZ_X, CVT_XU_F, CVT_F_X, CVT_F_XU, CLASS, REC7, RSQRT7
    r.op = VFOP_DIV;
    for (int i = 0; i < n32; i++) exp.set_u32(i, f32_to_bits(av[i] / bv[i]));
    h.expect_vec("fp32_fds_vfdiv", h.run_one(r, "fp32_vfdiv").data, exp);

    r.op = VFOP_RDIV;
    for (int i = 0; i < n32; i++) exp.set_u32(i, f32_to_bits(bv[i] / av[i]));
    h.expect_vec("fp32_fds_vfrdiv", h.run_one(r, "fp32_vfrdiv").data, exp);

    VecData sq32{};
    const float sv32[8] = {4.0f, 9.0f, 16.0f, 2.25f, 0.25f, 6.25f, 100.0f, 1.0f};
    for (int i = 0; i < n32; i++) {
      sq32.set_u32(i, f32_to_bits(sv32[i]));
      exp.set_u32(i, f32_to_bits(std::sqrt(sv32[i])));
    }
    r.op = VFOP_SQRT; r.vs2_data = sq32;
    h.expect_vec("fp32_fds_vfsqrt", h.run_one(r, "fp32_vfsqrt").data, exp);

    VecData cf_in{}, exp_rne{}, exp_rtz{}, exp_xu{};
    const float cfv[8]   = {3.6f, -2.4f, 0.0f, -100.5f, 42.5f, -1.5f, 7.25f, 128.0f};
    const int32_t erne[8] = {4, -2, 0, -100, 42, -2, 7, 128};
    const int32_t ertz[8] = {3, -2, 0, -100, 42, -1, 7, 128};
    const float ufv[8]   = {3.6f, 0.0f, 12.25f, 255.5f, 1000.0f, 1.5f, 42.75f, 65535.0f};
    const uint32_t exu[8] = {4U, 0U, 12U, 256U, 1000U, 2U, 43U, 65535U};
    VecData uf_in{};
    for (int i = 0; i < n32; i++) {
      cf_in.set_u32(i, f32_to_bits(cfv[i]));
      exp_rne.set_u32(i, static_cast<uint32_t>(erne[i]));
      exp_rtz.set_u32(i, static_cast<uint32_t>(ertz[i]));
      uf_in.set_u32(i, f32_to_bits(ufv[i]));
      exp_xu.set_u32(i, exu[i]);
    }
    r.op = VFOP_CVT_X_F; r.vs2_data = cf_in;
    h.expect_vec("fp32_fds_cvt_x_f", h.run_one(r, "fp32_cvt_x_f").data, exp_rne);
    r.op = VFOP_CVT_RTZ_X;
    h.expect_vec("fp32_fds_cvt_rtz_x", h.run_one(r, "fp32_cvt_rtz_x").data, exp_rtz);
    r.op = VFOP_CVT_XU_F; r.vs2_data = uf_in;
    h.expect_vec("fp32_fds_cvt_xu_f", h.run_one(r, "fp32_cvt_xu_f").data, exp_xu);

    VecData ci_in{}, ui_in{}, exp_fx{}, exp_fxu{};
    const int32_t  civ[8] = {0, -1, 42, -32768, 123456, -999999, 7, 1024};
    const uint32_t uiv[8] = {0U, 1U, 42U, 0x80000000U, 65535U, 1000000U, 7U, 1024U};
    for (int i = 0; i < n32; i++) {
      ci_in.set_u32(i, static_cast<uint32_t>(civ[i]));
      ui_in.set_u32(i, uiv[i]);
      exp_fx.set_u32(i, f32_to_bits(static_cast<float>(civ[i])));
      exp_fxu.set_u32(i, f32_to_bits(static_cast<float>(uiv[i])));
    }
    r.op = VFOP_CVT_F_X; r.vs2_data = ci_in;
    h.expect_vec("fp32_fds_cvt_f_x", h.run_one(r, "fp32_cvt_f_x").data, exp_fx);
    r.op = VFOP_CVT_F_XU; r.vs2_data = ui_in;
    h.expect_vec("fp32_fds_cvt_f_xu", h.run_one(r, "fp32_cvt_f_xu").data, exp_fxu);

    r.op = VFOP_CLASS; r.vs2_data = a;
    for (int i = 0; i < n32; i++) exp.set_u32(i, (av[i] < 0.0f) ? (1U << 1) : (1U << 6));
    h.expect_vec("fp32_fds_vfclass", h.run_one(r, "fp32_vfclass").data, exp);

    // vfrec7 & vfrsqrt7 on exact powers of two (sig7=127)
    VecData est_in{}, exp_rec7{}, exp_rsq7{};
    const float est_v[8]    = {1.0f, 2.0f, 4.0f, 0.5f, 1.0f, 4.0f, 16.0f, 0.25f};
    const uint32_t rec7_e[8] = {0x3F7F0000U, 0x3EFF0000U, 0x3E7F0000U, 0x3FFF0000U,
                                0x3F7F0000U, 0x3E7F0000U, 0x3D7F0000U, 0x407F0000U};
    const uint32_t rsq7_e[8] = {0x3F7F0000U, 0x3F340000U, 0x3EFF0000U, 0x3FB40000U,
                                0x3F7F0000U, 0x3EFF0000U, 0x3E7F0000U, 0x3FFF0000U};
    for (int i = 0; i < n32; i++) {
      est_in.set_u32(i, f32_to_bits(est_v[i]));
      exp_rec7.set_u32(i, rec7_e[i]);
      exp_rsq7.set_u32(i, rsq7_e[i]);
    }
    r.op = VFOP_REC7; r.vs2_data = est_in;
    h.expect_vec("fp32_fds_vfrec7", h.run_one(r, "fp32_vfrec7").data, exp_rec7);
    r.op = VFOP_RSQRT7;
    h.expect_vec("fp32_fds_vfrsqrt7", h.run_one(r, "fp32_vfrsqrt7").data, exp_rsq7);

    // Single-pass widening vfwmacc (FP32*FP32 + FP64 -> FP64) in MODE=1 ONLY
    if constexpr (kFp64Mode == 1) {
      VecData vd64{}, exp64{};
      for (int ln = 0; ln < kLanes; ln++) {
        for (int f = 0; f < 2; f++) {
          double d0 = 10.0 + static_cast<double>(ln * 2 + f);
          vd64.set_u64(ln * 2 + f, f64_to_bits(d0));
          double p = std::fma(static_cast<double>(bv[ln * 4 + f]),
                              static_cast<double>(av[ln * 4 + f]), d0);
          exp64.set_u64(ln * 2 + f, f64_to_bits(p));
        }
      }
      r.op = VFOP_WFMACC; r.vs2_data = a; r.vs1_data = b; r.vd_old = vd64; r.vl = static_cast<uint8_t>(kLanes * 2);
      h.expect_vec("fp32_to_fp64_vfwmacc", h.run_one(r, "vfwmacc_s_d").data, exp64);
    }
  }

  // Zvfh FP16 (4 beats/lane): exact IEEE-754 half-precision vfadd.h, vfmacc.h, vfwcvt (f16->f32), vfncvt (f32->f16)
  {
    const int n16 = kLanes * 8;
    // Exact FP16 encodings: 1.0=0x3C00, 1.5=0x3E00, 2.0=0x4000, -0.5=0xB800, 3.0=0x4200, 0.25=0x3400, 4.0=0x4400, -2.0=0xC000
    const uint16_t ah[8] = {0x3C00, 0x3E00, 0x4000, 0xB800, 0x4200, 0x3400, 0x4400, 0xC000};
    const uint16_t bh[8] = {0x4000, 0x4000, 0x3E00, 0x4400, 0x3800, 0x4400, 0x3800, 0x3C00};
    const uint16_t ch[8] = {0x3800, 0x3C00, 0x3C00, 0x4200, 0x3C00, 0x3C00, 0x4000, 0x4200};
    // Expected ah+bh: 3.0=0x4200, 3.5=0x4300, 3.5=0x4300, 3.5=0x4300, 3.5=0x4300, 4.25=0x4440, 4.5=0x4480, -1.0=0xBC00
    const uint16_t add_e[8] = {0x4200, 0x4300, 0x4300, 0x4300, 0x4300, 0x4440, 0x4480, 0xBC00};
    // Expected bh*ah+ch:
    //   0: 2.0*1.0+0.5 = 2.5 (0x4100)
    //   1: 2.0*1.5+1.0 = 4.0 (0x4400)
    //   2: 1.5*2.0+1.0 = 4.0 (0x4400)
    //   3: 4.0*(-0.5)+3.0 = 1.0 (0x3C00)
    //   4: 0.5*3.0+1.0 = 2.5 (0x4100)
    //   5: 4.0*0.25+1.0 = 2.0 (0x4000)
    //   6: 0.5*4.0+2.0 = 4.0 (0x4400)
    //   7: 1.0*(-2.0)+3.0 = 1.0 (0x3C00)
    const uint16_t fma_e[8] = {0x4100, 0x4400, 0x4400, 0x3C00, 0x4100, 0x4000, 0x4400, 0x3C00};

    VecData a{}, b{}, c{}, exp_add{}, exp_fma{};
    for (int i = 0; i < n16; i++) {
      a.set_u16(i, ah[i & 7]);
      b.set_u16(i, bh[i & 7]);
      c.set_u16(i, ch[i & 7]);
      exp_add.set_u16(i, add_e[i & 7]);
      exp_fma.set_u16(i, fma_e[i & 7]);
    }
    Req r{};
    r.is_fp = true; r.fp_fmt = FP_FMT_H; r.vsew = 1; r.vl = static_cast<uint8_t>(n16);
    r.vs2_data = a; r.vs1_data = b; r.vd_old = c;

    r.op = VFOP_ADD;
    h.expect_vec("zvfh_fp16_vfadd", h.run_one(r, "zvfh_vfadd").data, exp_add);

    r.op = VFOP_MACC;
    h.expect_vec("zvfh_fp16_vfmacc", h.run_one(r, "zvfh_vfmacc").data, exp_fma);

    // Zvfhmin vfwcvt.f.f.v (FP16 -> FP32)
    VecData exp_w{};
    const float wvals[4] = {1.0f, 1.5f, 2.0f, -0.5f};
    for (int ln = 0; ln < kLanes; ln++) {
      for (int e = 0; e < 4; e++) exp_w.set_u32(ln * 4 + e, f32_to_bits(wvals[e]));
    }
    r.op = VFOP_WCVT_FF; r.vl = static_cast<uint8_t>(kLanes * 4);
    h.expect_vec("zvfh_wcvt_h_to_s", h.run_one(r, "zvfh_wcvt").data, exp_w);

    // Zvfh shared FDS: SEW=16 vfcvt.f.x.v & vfcvt.x.f.v (signed int16 <-> FP16 exact round-trip!)
    const int16_t  i16v[8] = {0, -1, 1, -32768, 42, -16, 1024, -2048};
    const uint16_t f16v[8] = {0x0000, 0xBC00, 0x3C00, 0xF800, 0x5140, 0xCC00, 0x6400, 0xE800};
    VecData i16_in{}, f16_exp{};
    for (int i = 0; i < n16; i++) {
      i16_in.set_u16(i, static_cast<uint16_t>(i16v[i & 7]));
      f16_exp.set_u16(i, f16v[i & 7]);
    }
    r.vl = static_cast<uint8_t>(n16);
    r.op = VFOP_CVT_F_X; r.vs2_data = i16_in;
    h.expect_vec("zvfh_fds_cvt_f_x_e16", h.run_one(r, "zvfh_cvt_f_x").data, f16_exp);
    r.op = VFOP_CVT_X_F; r.vs2_data = f16_exp;
    h.expect_vec("zvfh_fds_cvt_x_f_e16", h.run_one(r, "zvfh_cvt_x_f").data, i16_in);
  }

  // Zvfbfwma BF16 Widening FMA (`vfwmaccbf16.vv` & `.vf`: BF16*BF16 + FP32 -> FP32 single rounding!)
  {
    const int n32 = kLanes * 4;
    const float af[8] = {1.5f, -2.25f, 0.75f, 3.5f, 1.25f, -0.5f, 4.0f, 0.125f};
    const float bf[8] = {2.0f, 1.5f, -4.0f, 0.5f, -3.0f, 6.0f, 0.25f, 8.0f};
    const float cf[8] = {0.125f, 10.0f, 1.5f, -0.75f, 4.25f, 2.5f, -1.0f, 0.5f};

    VecData a_bf{}, b_bf{}, vd_f32{}, exp_f32{};
    for (int ln = 0; ln < kLanes; ln++) {
      for (int e = 0; e < 4; e++) {
        uint16_t ha = f32_to_bf16_rne(af[ln * 4 + e]);
        uint16_t hb = f32_to_bf16_rne(bf[ln * 4 + e]);
        a_bf.set_u16(ln * 8 + e, ha);
        b_bf.set_u16(ln * 8 + e, hb);
        vd_f32.set_u32(ln * 4 + e, f32_to_bits(cf[ln * 4 + e]));
        float ref = std::fmaf(bf16_to_f32(hb), bf16_to_f32(ha), cf[ln * 4 + e]);
        exp_f32.set_u32(ln * 4 + e, f32_to_bits(ref));
      }
    }
    Req r{};
    r.is_fp = true; r.fp_fmt = FP_FMT_BF16; r.vsew = 1; r.vl = static_cast<uint8_t>(n32);
    r.op = VFOP_WFMACCBF16;
    r.vs2_data = a_bf; r.vs1_data = b_bf; r.vd_old = vd_f32;
    h.expect_vec("zvfbfwma_vfwmaccbf16_vv", h.run_one(r, "vfwmaccbf16_vv").data, exp_f32);

    // .vf form (scalar BF16 = -2.0 = 0xC000)
    uint16_t sc_bf = f32_to_bf16_rne(-2.0f);
    for (int ln = 0; ln < kLanes; ln++) {
      for (int e = 0; e < 4; e++) {
        uint16_t ha = a_bf.u16(ln * 8 + e);
        float ref = std::fmaf(bf16_to_f32(sc_bf), bf16_to_f32(ha), cf[ln * 4 + e]);
        exp_f32.set_u32(ln * 4 + e, f32_to_bits(ref));
      }
    }
    r.form = FORM_VX; r.scalar = sc_bf;
    h.expect_vec("zvfbfwma_vfwmaccbf16_vf", h.run_one(r, "vfwmaccbf16_vf").data, exp_f32);

    // Zvfbfmin vfncvtbf16.f.f.w (FP32 -> BF16)
    Req rn{};
    rn.is_fp = true; rn.fp_fmt = FP_FMT_BF16; rn.vsew = 1; rn.vl = static_cast<uint8_t>(n32);
    rn.op = VFOP_NCVT_FF; rn.vs2_data = vd_f32; rn.vd_old = VecData{};
    VecData exp_bf{};
    for (int ln = 0; ln < kLanes; ln++) {
      for (int e = 0; e < 4; e++) {
        exp_bf.set_u16(ln * 8 + e, f32_to_bf16_rne(cf[ln * 4 + e]));
      }
    }
    h.expect_vec("zvfbfmin_ncvt_s_to_bf16", h.run_one(rn, "ncvt_s_bf16").data, exp_bf);
  }
}

// -----------------------------------------------------------------------------
// Suite 4: Masking, vstart, Tail-Agnostic (vta/vma), Inactive fflags Suppression
// -----------------------------------------------------------------------------
void test_mask_vstart_tail(Harness& h) {
  // Integer SEW=32: vstart=1, vl=3 (or 6 for 2 lanes), mask=0b10101010, vta=1, vma=0
  {
    const int n32 = kLanes * 4;
    VecData a{}, b{}, old_v{}, exp{};
    for (int i = 0; i < n32; i++) {
      a.set_u32(i, 100U + static_cast<uint32_t>(i) * 10U);
      b.set_u32(i, 5U + static_cast<uint32_t>(i));
      old_v.set_u32(i, 0xA5A50000U + static_cast<uint32_t>(i));
    }
    const uint8_t vl     = static_cast<uint8_t>(n32 - 1);
    const uint8_t vstart = 1;
    uint32_t mask_bits   = 0;
    for (int ln = 0; ln < kLanes; ln++) {
      // Mask bits live at [ln*16 + e]
      mask_bits |= (0xAU << (ln * 16));  // elems 1, 3 active; elems 0, 2 masked off
    }
    for (int i = 0; i < n32; i++) {
      int ln = i / 4;
      int e  = i % 4;
      bool m = ((mask_bits >> (ln * 16 + e)) & 1U) != 0;
      if (i < vstart)      exp.set_u32(i, old_v.u32(i));
      else if (i >= vl)    exp.set_u32(i, 0xFFFFFFFFU);  // vta=1 -> all-ones
      else if (!m)         exp.set_u32(i, old_v.u32(i)); // vma=0 -> undisturbed
      else                 exp.set_u32(i, a.u32(i) + b.u32(i));
    }
    Req r{};
    r.vsew = 2; r.op = VOP_ADD; r.vl = vl; r.vstart = vstart;
    r.vta = true; r.vma = false; r.mask_en = true; r.mask = mask_bits;
    r.vs2_data = a; r.vs1_data = b; r.vd_old = old_v;
    h.expect_vec("mask_vstart_tail_int_e32", h.run_one(r, "mask_int").data, exp);
  }

  // FP32 inactive-element sNaN fflags suppression:
  // Put sNaN (0x7F800001) in masked-off elem 0 and tail elem 3; active elem 1 (1.0+2.0=3.0 exact)
  // must produce fflags == 0 (NO NV leakage!), vma=1 writes all-ones to elem 0, vta=0 preserves elem 3!
  {
    const int n32 = kLanes * 4;
    VecData a{}, b{}, old_v{}, exp{};
    uint32_t mask_bits = 0;
    for (int ln = 0; ln < kLanes; ln++) {
      a.set_u32(ln * 4 + 0, 0x7F800001U);  // sNaN (masked off!)
      a.set_u32(ln * 4 + 1, f32_to_bits(1.0f));
      a.set_u32(ln * 4 + 2, f32_to_bits(2.0f));
      a.set_u32(ln * 4 + 3, 0x7F800001U);  // sNaN (tail!)
      for (int e = 0; e < 4; e++) {
        b.set_u32(ln * 4 + e, f32_to_bits(2.0f));
        old_v.set_u32(ln * 4 + e, 0xBEEF0000U + static_cast<uint32_t>(ln * 4 + e));
      }
      mask_bits |= (0x6U << (ln * 16));  // elems 1, 2 unmasked; elems 0, 3 masked
    }
    const uint8_t vl = static_cast<uint8_t>(n32 - 1);
    for (int i = 0; i < n32; i++) {
      int ln = i / 4;
      int e  = i % 4;
      bool m = ((mask_bits >> (ln * 16 + e)) & 1U) != 0;
      if (i >= vl) exp.set_u32(i, old_v.u32(i));      // vta=0 -> undisturbed
      else if (!m) exp.set_u32(i, 0xFFFFFFFFU);       // vma=1 -> all-ones
      else         exp.set_u32(i, f32_to_bits(bits_to_f32(a.u32(i)) + 2.0f));
    }
    Req r{};
    r.is_fp = true; r.fp_fmt = FP_FMT_S; r.vsew = 2; r.op = VFOP_ADD;
    r.vl = vl; r.vstart = 0; r.vta = false; r.vma = true;
    r.mask_en = true; r.mask = mask_bits;
    r.vs2_data = a; r.vs1_data = b; r.vd_old = old_v;
    Rsp o = h.run_one(r, "fp32_snan_suppress");
    h.expect_vec("fp32_snan_suppress_data", o.data, exp);
    h.expect_u64("fp32_snan_suppress_fflags", o.fflags, 0);

    // Negative check: unmask elem 0 -> sNaN MUST raise NV!
    r.mask_en = false;
    Rsp o_nv = h.run_one(r, "fp32_snan_active");
    h.expect_u64("fp32_snan_active_nv", (o_nv.fflags & FL_NV) ? 1 : 0, 1);
  }
}

// -----------------------------------------------------------------------------
// Suite 5: 1-to-1 Wasm SIMD128 (v128) Operations
// -----------------------------------------------------------------------------
void test_wasm_v128(Harness& h) {
  VecData a{}, b{}, c{};
  for (int i = 0; i < kBytes; i++) {
    a.set_u8(i, static_cast<uint8_t>((i * 19 + 0x11) & 0xFF));
    b.set_u8(i, static_cast<uint8_t>((i * 29 + 0x83) & 0xFF));
    c.set_u8(i, static_cast<uint8_t>((i * 13 + 0x55) & 0xFF));
  }

  // v128.bitselect: (a & c) | (b & ~c)
  {
    Req r{};
    r.is_wasm = true; r.vsew = 0; r.op = VOP_BITSELECT;
    r.vs2_data = a; r.vs1_data = b; r.vd_old = c;
    VecData exp{};
    for (int i = 0; i < kBytes; i++) {
      exp.set_u8(i, static_cast<uint8_t>((a.u8(i) & c.u8(i)) | (b.u8(i) & static_cast<uint8_t>(~c.u8(i)))));
    }
    h.expect_vec("wasm_v128_bitselect", h.run_one(r, "v128_bitselect").data, exp);
  }

  // i8x16.swizzle: byte i = (idx < 16) ? a[idx] : 0 (per 128b lane)
  {
    VecData idx{};
    const uint8_t sw[16] = {15, 0, 16, 7, 255, 3, 14, 1, 8, 9, 17, 12, 4, 5, 20, 2};
    for (int ln = 0; ln < kLanes; ln++) {
      for (int i = 0; i < 16; i++) idx.set_u8(ln * 16 + i, sw[i]);
    }
    Req r{};
    r.is_wasm = true; r.vsew = 0; r.op = VOP_SWIZZLE;
    r.vs2_data = a; r.vs1_data = idx;
    VecData exp{};
    for (int ln = 0; ln < kLanes; ln++) {
      for (int i = 0; i < 16; i++) {
        uint8_t k = sw[i];
        exp.set_u8(ln * 16 + i, (k < 16) ? a.u8(ln * 16 + k) : 0);
      }
    }
    h.expect_vec("wasm_i8x16_swizzle", h.run_one(r, "i8x16_swizzle").data, exp);
  }

  // i8x16.shuffle: 32-byte cross-vector shuffle using lane indices in vd_old
  {
    VecData sel{};
    const uint8_t sh[16] = {0, 16, 1, 17, 15, 31, 8, 24, 3, 19, 12, 28, 7, 23, 14, 30};
    for (int ln = 0; ln < kLanes; ln++) {
      for (int i = 0; i < 16; i++) sel.set_u8(ln * 16 + i, sh[i]);
    }
    Req r{};
    r.is_wasm = true; r.vsew = 0; r.op = VOP_SHUFFLE;
    r.vs2_data = a; r.vs1_data = b; r.vd_old = sel;
    VecData exp{};
    for (int ln = 0; ln < kLanes; ln++) {
      for (int i = 0; i < 16; i++) {
        uint8_t k = sh[i];
        exp.set_u8(ln * 16 + i, (k < 16) ? a.u8(ln * 16 + k) : b.u8(ln * 16 + (k - 16)));
      }
    }
    h.expect_vec("wasm_i8x16_shuffle", h.run_one(r, "i8x16_shuffle").data, exp);
  }

  // i32x4.dot_i16x8_s
  {
    const int n16 = kLanes * 8;
    const int n32 = kLanes * 4;
    VecData x{}, y{}, exp{};
    for (int i = 0; i < n16; i++) {
      x.set_u16(i, static_cast<uint16_t>((i & 1) ? -300 * (i + 1) : 400 * (i + 1)));
      y.set_u16(i, static_cast<uint16_t>((i & 2) ? -120 * (i + 2) : 250 * (i + 1)));
    }
    for (int i = 0; i < n32; i++) {
      int32_t p0 = static_cast<int32_t>(static_cast<int16_t>(x.u16(i * 2))) *
                   static_cast<int32_t>(static_cast<int16_t>(y.u16(i * 2)));
      int32_t p1 = static_cast<int32_t>(static_cast<int16_t>(x.u16(i * 2 + 1))) *
                   static_cast<int32_t>(static_cast<int16_t>(y.u16(i * 2 + 1)));
      exp.set_u32(i, static_cast<uint32_t>(p0 + p1));
    }
    Req r{};
    r.is_wasm = true; r.vsew = 1; r.op = VOP_DOT_I16S;
    r.vs2_data = x; r.vs1_data = y;
    h.expect_vec("wasm_i32x4_dot_i16x8_s", h.run_one(r, "dot_i16x8_s").data, exp);
  }

  // i32x4.abs, i32x4.neg, i32x4.lt_s (all-ones/zeros lane mask!), f32x4.abs/neg/lt
  {
    const int n32 = kLanes * 4;
    VecData x{}, y{}, exp_abs{}, exp_lt{};
    for (int i = 0; i < n32; i++) {
      int32_t vx = (i & 1) ? -(1000 * (i + 1)) : (500 * (i + 1));
      int32_t vy = (i & 1) ? -500 : 1000;
      x.set_u32(i, static_cast<uint32_t>(vx));
      y.set_u32(i, static_cast<uint32_t>(vy));
      exp_abs.set_u32(i, static_cast<uint32_t>(vx < 0 ? -vx : vx));
      exp_lt.set_u32(i, (vx < vy) ? 0xFFFFFFFFU : 0x00000000U);
    }
    Req r{};
    r.is_wasm = true; r.vsew = 2; r.op = VOP_ABS; r.vs2_data = x;
    h.expect_vec("wasm_i32x4_abs", h.run_one(r, "i32x4_abs").data, exp_abs);

    r.op = VOP_MSLT; r.vs1_data = y;
    h.expect_vec("wasm_i32x4_lt_s", h.run_one(r, "i32x4_lt_s").data, exp_lt);

    // f32x4.abs, f32x4.neg, f32x4.lt (lane mask)
    VecData fx{}, fy{}, exp_fabs{}, exp_fneg{}, exp_flt{};
    const float fv[8] = {-1.5f, 2.25f, -0.0f, 3.5f, -4.0f, 0.5f, -7.25f, 8.0f};
    const float gv[8] = {1.0f, 1.0f, 1.0f, 4.0f, -5.0f, 0.5f, -1.0f, 7.0f};
    for (int i = 0; i < n32; i++) {
      uint32_t bx = f32_to_bits(fv[i]);
      fx.set_u32(i, bx);
      fy.set_u32(i, f32_to_bits(gv[i]));
      exp_fabs.set_u32(i, bx & 0x7FFFFFFFU);
      exp_fneg.set_u32(i, bx ^ 0x80000000U);
      exp_flt.set_u32(i, (fv[i] < gv[i]) ? 0xFFFFFFFFU : 0x00000000U);
    }
    Req rf{};
    rf.is_fp = true; rf.is_wasm = true; rf.fp_fmt = FP_FMT_S; rf.vsew = 2;
    rf.vs2_data = fx; rf.vs1_data = fy;
    rf.op = VFOP_ABS;
    h.expect_vec("wasm_f32x4_abs", h.run_one(rf, "f32x4_abs").data, exp_fabs);
    rf.op = VFOP_NEG;
    h.expect_vec("wasm_f32x4_neg", h.run_one(rf, "f32x4_neg").data, exp_fneg);
    rf.op = VFOP_MFLT;
    h.expect_vec("wasm_f32x4_lt", h.run_one(rf, "f32x4_lt").data, exp_flt);
  }

  // VOP_BITMASK across all 4 SEWs (8/16/32/64), both Wasm & RVV partial-vl modes!
  for (int sew = 0; sew <= 3; sew++) {
    VecData src{};
    for (int i = 0; i < kBytes; i++) {
      // Deterministic sign-bit pattern across every byte/lane
      uint8_t v = static_cast<uint8_t>(((i * 37 + sew * 19 + 5) & 0x7F) | (((i ^ (i >> 2) ^ sew) & 1) ? 0x80 : 0x00));
      src.set_u8(i, v);
    }
    VecData exp{};
    uint32_t exp_mask = 0;
    const int ebytes = 1 << sew;
    const int n_per_lane = 16 / ebytes;
    for (int ln = 0; ln < kLanes; ln++) {
      uint16_t bm = 0;
      for (int e = 0; e < n_per_lane; e++) {
        uint8_t msb_byte = src.u8(ln * 16 + e * ebytes + (ebytes - 1));
        if (msb_byte & 0x80u) bm |= static_cast<uint16_t>(1u << e);
      }
      exp.set_u16(ln * 8, bm);
      exp_mask |= (static_cast<uint32_t>(bm) << (ln * 16));
    }
    for (int is_wasm = 0; is_wasm <= 1; is_wasm++) {
      Req rb{};
      rb.is_wasm = (is_wasm != 0);
      rb.vsew = static_cast<uint8_t>(sew);
      rb.vl = static_cast<uint8_t>(kLanes * n_per_lane - 1); // partial vl in RVV mode must NOT corrupt upper bytes!
      rb.vta = true;
      rb.op = VOP_BITMASK;
      rb.vs2_data = src;
      Rsp o = h.run_one(rb, "vop_bitmask");
      h.expect_vec(is_wasm ? "wasm_bitmask_data" : "rvv_bitmask_data", o.data, exp);
      h.expect_u64(is_wasm ? "wasm_bitmask_is_mask" : "rvv_bitmask_is_mask", o.is_mask ? 1 : 0, 1);
      h.expect_u64(is_wasm ? "wasm_bitmask_mask" : "rvv_bitmask_mask", o.mask, exp_mask);
    }
  }

  // VOP_DOT_I8S / VOP_DOT_I8U / VOP_DOT_I8SU (4x 8x8 -> i32x4 + vd_old) for BOTH vsew=0 & vsew=2
  {
    const int n32 = kLanes * 4;
    VecData a8{}, b8{}, acc{};
    // Include extreme signed/unsigned corner values (-128, 127, 255, 0)
    const uint8_t pat_a[16] = {0x80, 0x7F, 0xFF, 0x01,  0x80, 0x80, 0x80, 0x80,
                               0x7F, 0x7F, 0x00, 0xFE,  0xC0, 0x40, 0xAA, 0x55};
    const uint8_t pat_b[16] = {0x80, 0x7F, 0x02, 0xFF,  0xFF, 0xFF, 0x01, 0x80,
                               0xFF, 0x01, 0xFF, 0x03,  0x11, 0x22, 0x33, 0x44};
    for (int ln = 0; ln < kLanes; ln++) {
      for (int i = 0; i < 16; i++) {
        a8.set_u8(ln * 16 + i, static_cast<uint8_t>(pat_a[i] ^ (ln * 0x13)));
        b8.set_u8(ln * 16 + i, static_cast<uint8_t>(pat_b[i] ^ (ln * 0x27)));
      }
      for (int w = 0; w < 4; w++) {
        acc.set_u32(ln * 4 + w, 0x10000000U + static_cast<uint32_t>(ln * 4 + w) * 0x12345U);
      }
    }
    const uint8_t ops[3] = {VOP_DOT_I8S, VOP_DOT_I8U, VOP_DOT_I8SU};
    const char* names[3] = {"vop_dot_i8s", "vop_dot_i8u", "vop_dot_i8su"};
    for (int m = 0; m < 3; m++) {
      VecData exp{};
      for (int w = 0; w < n32; w++) {
        int32_t sum = static_cast<int32_t>(acc.u32(w));
        for (int j = 0; j < 4; j++) {
          uint8_t ua = a8.u8(w * 4 + j);
          uint8_t ub = b8.u8(w * 4 + j);
          int32_t va = (m == 1) ? static_cast<int32_t>(ua) : static_cast<int32_t>(static_cast<int8_t>(ua));
          int32_t vb = (m == 0) ? static_cast<int32_t>(static_cast<int8_t>(ub)) : static_cast<int32_t>(ub);
          sum = static_cast<int32_t>(static_cast<uint32_t>(sum) + static_cast<uint32_t>(va * vb));
        }
        exp.set_u32(w, static_cast<uint32_t>(sum));
      }
      for (uint8_t vsew : {uint8_t(0), uint8_t(2)}) {
        Req rd{};
        rd.is_wasm = (vsew == 0);
        rd.vsew = vsew;
        rd.vl = static_cast<uint8_t>((vsew == 0) ? kBytes : n32);
        rd.op = ops[m];
        rd.vs2_data = a8;
        rd.vs1_data = b8;
        rd.vd_old = acc;
        h.expect_vec(names[m], h.run_one(rd, names[m]).data, exp);
      }
    }
  }
}

// -----------------------------------------------------------------------------
// Suite 6: Internal Reset-Free 2R1W $mem_v2 VRF SRAM & v0 Mask Shadow
// -----------------------------------------------------------------------------
void test_internal_vrf(Harness& h) {
  // Preload v0 (mask), v2/v3 (vs2), v4/v5 (vs1), v6/v7 (vd_old)
  h.vrf_write128(0, 0x0000000000000005ULL, 0ULL);  // mask = 0b0101 (elems 0, 2 active)
  h.vrf_write128(2, 0x0000000200000001ULL, 0x0000000400000003ULL);
  h.vrf_write128(3, 0x0000000600000005ULL, 0x0000000800000007ULL);
  h.vrf_write128(4, 0x0000002000000010ULL, 0x0000004000000030ULL);
  h.vrf_write128(5, 0x0000006000000050ULL, 0x0000008000000070ULL);
  h.vrf_write128(6, 0xBBBBBBBBAAAAAAAAULL, 0xDDDDDDDDCCCCCCCCULL);
  h.vrf_write128(7, 0x2222222211111111ULL, 0x4444444433333333ULL);

  // VRF-backed vadd.vv v6, v2, v4 (SEW=32, unmasked) -> v6 = v2 + v4
  Req r{};
  r.use_vrf = true; r.vsew = 2; r.vl = static_cast<uint8_t>(kLanes * 4);
  r.op = VOP_ADD; r.vd = 6; r.vs2 = 2; r.vs1 = 4; r.vta = true;
  Rsp o = h.run_one(r, "vrf_vadd_vv");
  auto r6 = h.vrf_read128(6);
  h.expect_u64("vrf_vadd_v6_lo", r6[0], 0x0000002200000011ULL);
  h.expect_u64("vrf_vadd_v6_hi", r6[1], 0x0000004400000033ULL);
  h.expect_u64("vrf_vadd_rsp_lo", o.data.u64(0), 0x0000002200000011ULL);
  if (kLanes == 2) {
    auto r7 = h.vrf_read128(7);
    h.expect_u64("vrf_vadd_v7_lo", r7[0], 0x0000006600000055ULL);
    h.expect_u64("vrf_vadd_v7_hi", r7[1], 0x0000008800000077ULL);
  }

  // VRF-backed 3-source vmacc.vv v6, v2, v4 (v6 = v6 + v2*v4)
  r.op = VOP_MACC; r.vd = 6; r.vs2 = 2; r.vs1 = 4;
  (void)h.run_one(r, "vrf_vmacc_vv");
  auto r6m = h.vrf_read128(6);
  // elem0: 0x11 + 1*0x10 = 0x21; elem1: 0x22 + 2*0x20 = 0x62
  // elem2: 0x33 + 3*0x30 = 0xC3; elem3: 0x44 + 4*0x40 = 0x144
  h.expect_u64("vrf_vmacc_v6_lo", r6m[0], 0x0000006200000021ULL);
  h.expect_u64("vrf_vmacc_v6_hi", r6m[1], 0x00000144000000C3ULL);

  // VEC_FP64_MODE == 0: trapped VRF-backed FP64 op MUST NOT clobber internal VRF!
  if constexpr (kFp64Mode == 0) {
    Req rt{};
    rt.use_vrf = true; rt.is_fp = true; rt.fp_fmt = FP_FMT_D; rt.vsew = 3;
    rt.vl = static_cast<uint8_t>(kLanes * 2);
    rt.op = VFOP_MACC; rt.vd = 6; rt.vs2 = 2; rt.vs1 = 4; rt.vta = true;
    Rsp tr = h.run_one(rt, "vrf_fp64_trap");
    h.expect_u64("vrf_fp64_trap_flag", tr.fp64_trap ? 1 : 0, 1);
    h.expect_u64("vrf_fp64_trap_illegal", tr.illegal ? 1 : 0, 1);
    auto r6_after = h.vrf_read128(6);
    h.expect_u64("vrf_fp64_trap_v6_lo_unchanged", r6_after[0], 0x0000006200000021ULL);
    h.expect_u64("vrf_fp64_trap_v6_hi_unchanged", r6_after[1], 0x00000144000000C3ULL);
  }
}

// -----------------------------------------------------------------------------
// Suite 7: True II=1 Sustained Pipelined Throughput Benchmark (Int + FP64 + FP32/BF16)
// -----------------------------------------------------------------------------
void test_ii1_throughput(Harness& h) {
  // 7a. Stream 32 consecutive mixed Int/Zvbb/Mul/Wasm-v128 vectors -> MUST achieve II = 1.000!
  constexpr int kIntBurst = 32;
  std::vector<Req> reqs(kIntBurst);
  std::vector<VecData> exps(kIntBurst);
  const int n32 = kLanes * 4;

  for (int t = 0; t < kIntBurst; t++) {
    Req& r = reqs[static_cast<size_t>(t)];
    r.vsew = 2;
    r.vl   = static_cast<uint8_t>(n32);
    r.tag  = static_cast<uint8_t>(t + 1);
    for (int i = 0; i < n32; i++) {
      r.vs2_data.set_u32(i, 0x1000U + static_cast<uint32_t>(t * 17 + i * 3));
      r.vs1_data.set_u32(i, 0x0005U + static_cast<uint32_t>((t + i) & 15));
      r.vd_old.set_u32(i, 0x0100U + static_cast<uint32_t>(t * 7 + i));
    }
    int kind = t & 3;
    if (kind == 0) {
      r.op = VOP_ADD;
      for (int i = 0; i < n32; i++) exps[static_cast<size_t>(t)].set_u32(i, r.vs2_data.u32(i) + r.vs1_data.u32(i));
    } else if (kind == 1) {
      r.op = VOP_MACC;
      for (int i = 0; i < n32; i++) exps[static_cast<size_t>(t)].set_u32(i, r.vd_old.u32(i) + r.vs2_data.u32(i) * r.vs1_data.u32(i));
    } else if (kind == 2) {
      r.op = VOP_ROL;
      for (int i = 0; i < n32; i++) {
        uint32_t v = r.vs2_data.u32(i);
        uint32_t s = r.vs1_data.u32(i) & 31U;
        exps[static_cast<size_t>(t)].set_u32(i, (s == 0) ? v : ((v << s) | (v >> (32U - s))));
      }
    } else {
      r.is_wasm = true;
      r.op = VOP_BITSELECT;
      for (int i = 0; i < n32; i++) {
        uint32_t a = r.vs2_data.u32(i), b = r.vs1_data.u32(i), c = r.vd_old.u32(i);
        exps[static_cast<size_t>(t)].set_u32(i, (a & c) | (b & ~c));
      }
    }
  }

  int sent = 0, recvd = 0;
  uint64_t start_cyc = h.cycles;
  uint64_t issue_done_cyc = 0;
  for (int cyc = 0; cyc < 200 && recvd < kIntBurst; cyc++) {
    if (sent < kIntBurst) {
      h.drive_req(reqs[static_cast<size_t>(sent)]);
    } else {
      h.dut.req_valid_i = 0;
    }
    h.dut.eval();
    bool fire_in  = (sent < kIntBurst) && (h.dut.req_ready_o != 0);
    bool fire_out = (h.dut.rsp_valid_o != 0);
    if (fire_out) {
      Rsp o = h.sample_rsp();
      h.expect_u64("int_ii1_tag", o.tag, static_cast<uint64_t>(recvd + 1));
      h.expect_vec("int_ii1_data", o.data, exps[static_cast<size_t>(recvd)]);
      recvd++;
    }
    if (fire_in) {
      sent++;
      if (sent == kIntBurst) issue_done_cyc = h.cycles + 1;
    }
    h.tick();
  }
  uint64_t issue_span = issue_done_cyc - start_cyc;
  h.expect_u64("int_ii1_sent", static_cast<uint64_t>(sent), kIntBurst);
  h.expect_u64("int_ii1_recvd", static_cast<uint64_t>(recvd), kIntBurst);
  h.expect_u64("int_ii1_cycles_eq_32", issue_span, kIntBurst);

  // 7b. Stream 16 consecutive native FP32 vfmacc vectors -> MUST achieve II = 1.000 (4*kLanes FP32-FMA/cyc)!
  constexpr int kFp32Burst = 16;
  std::vector<Req> f32_reqs(kFp32Burst);
  std::vector<VecData> f32_exps(kFp32Burst);
  for (int t = 0; t < kFp32Burst; t++) {
    Req& r = f32_reqs[static_cast<size_t>(t)];
    r.is_fp = true; r.fp_fmt = FP_FMT_S; r.vsew = 2; r.vl = static_cast<uint8_t>(n32);
    r.op = VFOP_MACC; r.tag = static_cast<uint8_t>(0x40 + t);
    for (int i = 0; i < n32; i++) {
      float a = 1.0f + 0.25f * static_cast<float>((t + i) & 7);
      float b = 2.0f + 0.5f * static_cast<float>(i & 3);
      float c = -0.5f * static_cast<float>(t);
      r.vs2_data.set_u32(i, f32_to_bits(a));
      r.vs1_data.set_u32(i, f32_to_bits(b));
      r.vd_old.set_u32(i, f32_to_bits(c));
      f32_exps[static_cast<size_t>(t)].set_u32(i, f32_to_bits(std::fmaf(b, a, c)));
    }
  }
  sent = 0; recvd = 0;
  start_cyc = h.cycles;
  issue_done_cyc = 0;
  for (int cyc = 0; cyc < 200 && recvd < kFp32Burst; cyc++) {
    if (sent < kFp32Burst) h.drive_req(f32_reqs[static_cast<size_t>(sent)]);
    else h.dut.req_valid_i = 0;
    h.dut.eval();
    bool fire_in  = (sent < kFp32Burst) && (h.dut.req_ready_o != 0);
    bool fire_out = (h.dut.rsp_valid_o != 0);
    if (fire_out) {
      Rsp o = h.sample_rsp();
      h.expect_u64("fp32_ii1_tag", o.tag, static_cast<uint64_t>(0x40 + recvd));
      h.expect_vec("fp32_ii1_data", o.data, f32_exps[static_cast<size_t>(recvd)]);
      recvd++;
    }
    if (fire_in) {
      sent++;
      if (sent == kFp32Burst) issue_done_cyc = h.cycles + 1;
    }
    h.tick();
  }
  uint64_t fp32_span = issue_done_cyc - start_cyc;
  h.expect_u64("fp32_ii1_recvd", static_cast<uint64_t>(recvd), kFp32Burst);
  h.expect_u64("fp32_ii1_cycles_eq_16", fp32_span, kFp32Burst);

  // 7c. Stream 16 consecutive Zvfbfwma vfwmaccbf16 vectors -> Wave 15A native 4x/lane achieves II = 1.000 (16 cyc)!
  constexpr int kBfBurst = 16;
  std::vector<Req> bf_reqs(kBfBurst);
  std::vector<VecData> bf_exps(kBfBurst);
  for (int t = 0; t < kBfBurst; t++) {
    Req& r = bf_reqs[static_cast<size_t>(t)];
    r.is_fp = true; r.fp_fmt = FP_FMT_BF16; r.vsew = 1; r.vl = static_cast<uint8_t>(n32);
    r.op = VFOP_WFMACCBF16; r.tag = static_cast<uint8_t>(0x80 + t);
    for (int ln = 0; ln < kLanes; ln++) {
      for (int e = 0; e < 4; e++) {
        uint16_t ha = f32_to_bf16_rne(1.0f + 0.5f * static_cast<float>((t + e) & 7));
        uint16_t hb = f32_to_bf16_rne(2.0f - 0.25f * static_cast<float>(e));
        float vc    = static_cast<float>(t) * 0.5f;
        r.vs2_data.set_u16(ln * 8 + e, ha);
        r.vs1_data.set_u16(ln * 8 + e, hb);
        r.vd_old.set_u32(ln * 4 + e, f32_to_bits(vc));
        float ref = std::fmaf(bf16_to_f32(hb), bf16_to_f32(ha), vc);
        bf_exps[static_cast<size_t>(t)].set_u32(ln * 4 + e, f32_to_bits(ref));
      }
    }
  }
  sent = 0; recvd = 0;
  start_cyc = h.cycles;
  issue_done_cyc = 0;
  for (int cyc = 0; cyc < 200 && recvd < kBfBurst; cyc++) {
    if (sent < kBfBurst) h.drive_req(bf_reqs[static_cast<size_t>(sent)]);
    else h.dut.req_valid_i = 0;
    h.dut.eval();
    bool fire_in  = (sent < kBfBurst) && (h.dut.req_ready_o != 0);
    bool fire_out = (h.dut.rsp_valid_o != 0);
    if (fire_out) {
      Rsp o = h.sample_rsp();
      h.expect_u64("bf16_wma_tag", o.tag, static_cast<uint64_t>(0x80 + recvd));
      h.expect_vec("bf16_wma_data", o.data, bf_exps[static_cast<size_t>(recvd)]);
      recvd++;
    }
    if (fire_in) {
      sent++;
      if (sent == kBfBurst) issue_done_cyc = h.cycles + 1;
    }
    h.tick();
  }
  uint64_t bf_span = issue_done_cyc - start_cyc;
  h.expect_u64("bf16_wma_recvd", static_cast<uint64_t>(recvd), kBfBurst);
  h.expect_u64("bf16_wma_ii1_cycles_eq_16", bf_span, kBfBurst);

  // 7d. Lossless Backpressure Stress on FP32 burst (toggle rsp_ready_i=0 every 3rd cycle)
  {
    sent = 0; recvd = 0;
    for (int cyc = 0; cyc < 400 && recvd < kFp32Burst; cyc++) {
      h.dut.rsp_ready_i = ((cyc % 3) != 0) ? 1 : 0;
      if (sent < kFp32Burst) h.drive_req(f32_reqs[static_cast<size_t>(sent)]);
      else h.dut.req_valid_i = 0;
      h.dut.eval();
      bool fire_in  = (sent < kFp32Burst) && (h.dut.req_ready_o != 0);
      bool fire_out = (h.dut.rsp_valid_o != 0) && (h.dut.rsp_ready_i != 0);
      if (fire_out) {
        Rsp o = h.sample_rsp();
        h.expect_u64("fp32_bp_tag", o.tag, static_cast<uint64_t>(0x40 + recvd));
        h.expect_vec("fp32_bp_data", o.data, f32_exps[static_cast<size_t>(recvd)]);
        recvd++;
      }
      if (fire_in) sent++;
      h.tick();
    }
    h.dut.rsp_ready_i = 1;
    h.expect_u64("fp32_bp_recvd", static_cast<uint64_t>(recvd), kFp32Burst);
  }

  // 7e. (VEC_FP64_MODE == 1) Shared 2-Phase/4-Phase FP64 Stream + Mid-Split Backpressure Stress
  uint64_t fp64_span = 0;
  constexpr int kFp64Burst = 8;
  if constexpr (kFp64Mode == 1) {
    std::vector<Req> f64_reqs(kFp64Burst);
    std::vector<VecData> f64_exps(kFp64Burst);
    const int n64 = kLanes * 2;
    for (int t = 0; t < kFp64Burst; t++) {
      Req& r = f64_reqs[static_cast<size_t>(t)];
      r.is_fp = true; r.fp_fmt = FP_FMT_D; r.vsew = 3; r.vl = static_cast<uint8_t>(n64);
      r.op = VFOP_MACC; r.tag = static_cast<uint8_t>(0xC0 + t);
      for (int i = 0; i < n64; i++) {
        double a = 1.0 + 0.25 * static_cast<double>(t + i);
        double b = 2.0 + 0.5 * static_cast<double>(i);
        double c = -0.5 * static_cast<double>(t);
        r.vs2_data.set_u64(i, f64_to_bits(a));
        r.vs1_data.set_u64(i, f64_to_bits(b));
        r.vd_old.set_u64(i, f64_to_bits(c));
        f64_exps[static_cast<size_t>(t)].set_u64(i, f64_to_bits(std::fma(b, a, c)));
      }
    }
    sent = 0; recvd = 0;
    start_cyc = h.cycles;
    issue_done_cyc = 0;
    for (int cyc = 0; cyc < 2000 && recvd < kFp64Burst; cyc++) {
      // Also inject periodic backpressure on the second half of the stream!
      h.dut.rsp_ready_i = (recvd >= 4 && ((cyc & 3) == 0)) ? 0 : 1;
      if (sent < kFp64Burst) h.drive_req(f64_reqs[static_cast<size_t>(sent)]);
      else h.dut.req_valid_i = 0;
      h.dut.eval();
      bool fire_in  = (sent < kFp64Burst) && (h.dut.req_ready_o != 0);
      bool fire_out = (h.dut.rsp_valid_o != 0) && (h.dut.rsp_ready_i != 0);
      if (fire_out) {
        Rsp o = h.sample_rsp();
        h.expect_u64("fp64_split_tag", o.tag, static_cast<uint64_t>(0xC0 + recvd));
        h.expect_u64("fp64_split_notrap", o.fp64_trap ? 1 : 0, 0);
        h.expect_vec("fp64_split_data", o.data, f64_exps[static_cast<size_t>(recvd)]);
        recvd++;
      }
      if (fire_in) {
        sent++;
        if (sent == kFp64Burst) issue_done_cyc = h.cycles + 1;
      }
      h.tick();
    }
    h.dut.rsp_ready_i = 1;
    fp64_span = issue_done_cyc - start_cyc;
    h.expect_u64("fp64_split_recvd", static_cast<uint64_t>(recvd), kFp64Burst);
  }

  // 7f. Mid-Flight Flush Recovery Test (flush active FP pipeline, verify clean drain & follow-up op)
  {
    h.drive_req(f32_reqs[0]);
    h.tick();
    h.drive_req(f32_reqs[1]);
    h.tick();
    h.dut.req_valid_i = 0;
    h.dut.flush_i     = 1;
    h.tick();
    h.dut.flush_i     = 0;
    h.tick();
    h.expect_u64("flush_clears_busy", h.dut.o_busy_o ? 1 : 0, 0);
    h.expect_u64("flush_clears_rsp", h.dut.rsp_valid_o ? 1 : 0, 0);
    Rsp post = h.run_one(f32_reqs[2], "post_flush_fp32");
    h.expect_vec("post_flush_fp32_data", post.data, f32_exps[2]);
  }

  std::printf(
      "VPU_PIPE128_THROUGHPUT[LANES=%d,FP64_MODE=%d]: int32_burst=%d/%llucyc (II=%.2f, %dB/cyc) "
      "fp32_fma=%d/%llucyc (II=%.2f, %d FP32-FMA/cyc) "
      "bf16_wma=%d/%llucyc (II=%.2f, %d FP32-FMA/cyc) "
      "fp64_split=%d/%llucyc\n",
      kLanes, kFp64Mode,
      kIntBurst, static_cast<unsigned long long>(issue_span),
      static_cast<double>(issue_span) / static_cast<double>(kIntBurst), kLanes * 16,
      kFp32Burst, static_cast<unsigned long long>(fp32_span),
      static_cast<double>(fp32_span) / static_cast<double>(kFp32Burst), kLanes * 4,
      kBfBurst, static_cast<unsigned long long>(bf_span),
      static_cast<double>(bf_span) / static_cast<double>(kBfBurst), kLanes * 4,
      (kFp64Mode == 1) ? kFp64Burst : 0, static_cast<unsigned long long>(fp64_span));
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  Harness h;
  h.reset();

  test_rvv_int(h);
  test_rvv_zvbb(h);
  test_rvv_fp(h);
  test_mask_vstart_tail(h);
  test_wasm_v128(h);
  test_internal_vrf(h);
  test_ii1_throughput(h);

  std::printf("VPU_PIPE128_SUMMARY[LANES=%d,FP64_MODE=%d]: checks=%llu errors=%llu cycles=%llu "
              "issues=%u retires=%u fpu_issues=%u\n",
              kLanes, kFp64Mode,
              static_cast<unsigned long long>(h.checks),
              static_cast<unsigned long long>(h.errors),
              static_cast<unsigned long long>(h.cycles),
              static_cast<unsigned>(h.dut.o_issue_cnt_o),
              static_cast<unsigned>(h.dut.o_retire_cnt_o),
              static_cast<unsigned>(h.dut.o_fpu_issue_cnt_o));

  if (h.errors != 0) {
    std::printf("RESULT: FAIL\n");
    return 1;
  }
  std::printf("RESULT: PASS\n");
  return 0;
}
