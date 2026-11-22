// ============================================================================
// tb_vec_rep.cpp — Unit testbench for mosaic_vec_rep (VX-03)
//
// Verifies bit-for-bit agreement against a brute-force REPR_FULL reference
// across:
//   - SEW = {8, 16, 32, 64} and modular SEW wraparound
//   - All closed operations (VADD, VSUB, VAND, VOR, VXOR, VMUL_SCALAR)
//   - Full-element inspection for REPR_UNIFORM / REPR_AFFINE / REPR_SPARSE / REPR_FULL
//   - vl == 0 complete no-op
//   - vstart > 0 prestart preservation
//   - Partial mask + mu/ma, tail + tu/ta
//   - Saturation/widening/FP-rounding fallback
//   - Partial fault + restart from new_vstart_o
//   - Randomized differential campaign against brute-force REPR_FULL reference
// ============================================================================

#include <verilated.h>

#include <array>
#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_vec_rep.h"

namespace {

constexpr uint8_t kReprFull    = 0;
constexpr uint8_t kReprUniform = 1;
constexpr uint8_t kReprAffine  = 2;
constexpr uint8_t kReprSparse  = 3;

constexpr uint8_t kVopAdd       = 0;
constexpr uint8_t kVopSub       = 1;
constexpr uint8_t kVopAnd       = 2;
constexpr uint8_t kVopOr        = 3;
constexpr uint8_t kVopXor       = 4;
constexpr uint8_t kVopMulScalar = 5;

constexpr int kMaxElems = 16;

uint64_t SewMask(uint8_t vsew) {
  switch (vsew) {
    case 0: return 0x00000000000000FFULL;
    case 1: return 0x000000000000FFFFULL;
    case 2: return 0x00000000FFFFFFFFULL;
    default: return 0xFFFFFFFFFFFFFFFFULL;
  }
}

void PackVec16(VlWide<32>& dst, const std::array<uint64_t, kMaxElems>& elems) {
  for (int i = 0; i < kMaxElems; ++i) {
    dst[2 * i]     = static_cast<uint32_t>(elems[i] & 0xFFFFFFFFULL);
    dst[2 * i + 1] = static_cast<uint32_t>(elems[i] >> 32);
  }
}

uint64_t ReadElem16(const VlWide<32>& src, int idx) {
  return static_cast<uint64_t>(src[2 * idx]) |
         (static_cast<uint64_t>(src[2 * idx + 1]) << 32);
}

struct VecCase {
  uint8_t op;
  uint8_t vsew;
  uint8_t vl;
  uint8_t vstart;
  bool    vta;
  bool    vma;
  bool    mask_en;
  uint16_t mask;
  bool    use_scalar;
  bool    is_sat;
  bool    is_widen;
  bool    is_fp_round;
  bool    partial_fault;
  uint8_t fault_elem;
  std::array<uint64_t, kMaxElems> vs2;
  std::array<uint64_t, kMaxElems> vs1;
  uint64_t scalar;
  std::array<uint64_t, kMaxElems> old_dst;
};

struct VecRefResult {
  std::array<uint64_t, kMaxElems> vd;
  bool    fault;
  uint8_t new_vstart;
};

VecRefResult EvalBruteForceRef(const VecCase& c) {
  VecRefResult out{};
  const uint64_t smask = SewMask(c.vsew);
  const uint8_t vl_eff = c.vl > kMaxElems ? kMaxElems : c.vl;
  out.fault = c.partial_fault && (vl_eff > 0) &&
              (c.fault_elem >= c.vstart) && (c.fault_elem < vl_eff);
  out.new_vstart = out.fault ? c.fault_elem : 0;

  if (vl_eff == 0) {
    out.vd = c.old_dst;
    return out;
  }

  for (int i = 0; i < kMaxElems; ++i) {
    if (i < c.vstart) {
      out.vd[i] = c.old_dst[i];
    } else if (i >= vl_eff) {
      out.vd[i] = c.vta ? smask : c.old_dst[i];
    } else if (out.fault && i >= c.fault_elem) {
      out.vd[i] = c.old_dst[i];
    } else if (c.mask_en && (((c.mask >> i) & 1U) == 0U)) {
      out.vd[i] = c.vma ? smask : c.old_dst[i];
    } else {
      const uint64_t a = c.vs2[i] & smask;
      const uint64_t b = (c.op == kVopMulScalar || c.use_scalar)
                             ? (c.scalar & smask)
                             : (c.vs1[i] & smask);
      uint64_t raw = 0;
      switch (c.op) {
        case kVopAdd:       raw = a + b; break;
        case kVopSub:       raw = a - b; break;
        case kVopAnd:       raw = a & b; break;
        case kVopOr:        raw = a | b; break;
        case kVopXor:       raw = a ^ b; break;
        case kVopMulScalar: raw = a * b; break;
        default:            raw = 0; break;
      }
      out.vd[i] = raw & smask;
    }
  }
  return out;
}

void Step(Vmosaic_vec_rep* dut, mosaic::ClockDriver* clk) {
  dut->clk_i = 0;
  dut->eval();
  dut->clk_i = 1;
  dut->eval();
  clk->Tick();
}

void Reset(Vmosaic_vec_rep* dut, mosaic::ClockDriver* clk) {
  dut->rst_i          = 1;
  dut->req_valid_i    = 0;
  dut->op_i           = 0;
  dut->vsew_i         = 0;
  dut->vl_i           = 0;
  dut->vstart_i       = 0;
  dut->vta_i          = 0;
  dut->vma_i          = 0;
  dut->mask_en_i      = 0;
  dut->mask_i         = 0;
  dut->use_scalar_i   = 0;
  dut->is_sat_i       = 0;
  dut->is_widen_i     = 0;
  dut->is_fp_round_i  = 0;
  dut->partial_fault_i = 0;
  dut->fault_elem_i   = 0;
  dut->scalar_i       = 0;
  std::array<uint64_t, kMaxElems> zeros{};
  PackVec16(dut->vs2_data_i, zeros);
  PackVec16(dut->vs1_data_i, zeros);
  PackVec16(dut->old_dst_i, zeros);
  for (int i = 0; i < 4; ++i) Step(dut, clk);
  dut->rst_i = 0;
  Step(dut, clk);
}

void RunAndVerify(Vmosaic_vec_rep* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep,
                  const VecCase& c, const char* label,
                  int expect_cf = -1, int expect_dst_repr = -1, int expect_vs2_repr = -1) {
  dut->req_valid_i     = 1;
  dut->op_i            = c.op;
  dut->vsew_i          = c.vsew;
  dut->vl_i            = c.vl;
  dut->vstart_i        = c.vstart;
  dut->vta_i           = c.vta ? 1 : 0;
  dut->vma_i           = c.vma ? 1 : 0;
  dut->mask_en_i       = c.mask_en ? 1 : 0;
  dut->mask_i          = c.mask;
  dut->use_scalar_i    = c.use_scalar ? 1 : 0;
  dut->is_sat_i        = c.is_sat ? 1 : 0;
  dut->is_widen_i      = c.is_widen ? 1 : 0;
  dut->is_fp_round_i   = c.is_fp_round ? 1 : 0;
  dut->partial_fault_i = c.partial_fault ? 1 : 0;
  dut->fault_elem_i    = c.fault_elem;
  dut->scalar_i        = c.scalar;
  PackVec16(dut->vs2_data_i, c.vs2);
  PackVec16(dut->vs1_data_i, c.vs1);
  PackVec16(dut->old_dst_i, c.old_dst);

  Step(dut, clk);
  dut->req_valid_i = 0;

  rep->Check(dut->rsp_valid_o == 1, std::string(label) + ": rsp_valid_o == 1");
  const VecRefResult ref = EvalBruteForceRef(c);

  if (expect_cf >= 0) {
    rep->Check(dut->dst_closed_form_used_o == static_cast<uint8_t>(expect_cf),
               std::string(label) + ": dst_closed_form_used_o matches");
    rep->Check(dut->dst_materialized_o == static_cast<uint8_t>(1 - expect_cf),
               std::string(label) + ": dst_materialized_o matches");
  }
  if (expect_dst_repr >= 0) {
    rep->Check(dut->dst_repr_o == static_cast<uint8_t>(expect_dst_repr),
               std::string(label) + ": dst_repr_o matches");
  }
  if (expect_vs2_repr >= 0) {
    rep->Check(dut->vs2_repr_o == static_cast<uint8_t>(expect_vs2_repr),
               std::string(label) + ": vs2_repr_o matches");
  }

  rep->Check(dut->fault_o == (ref.fault ? 1 : 0), std::string(label) + ": fault_o matches");
  rep->Check(dut->new_vstart_o == ref.new_vstart, std::string(label) + ": new_vstart_o matches");

  for (int i = 0; i < kMaxElems; ++i) {
    const uint64_t got = ReadElem16(dut->vd_data_o, i);
    if (got != ref.vd[i]) {
      rep->Mismatch(std::string(label) + " elem[" + std::to_string(i) + "]",
                    mosaic::Hex(ref.vd[i]), mosaic::Hex(got));
    }
    rep->Check(got == ref.vd[i], std::string(label) + " elem[" + std::to_string(i) + "]");
  }
}

std::array<uint64_t, kMaxElems> MakeOldDst(uint64_t tag) {
  std::array<uint64_t, kMaxElems> out{};
  for (int i = 0; i < kMaxElems; ++i) {
    out[i] = tag ^ (0x1111000000000000ULL + static_cast<uint64_t>(i) * 0x0101010101010101ULL);
  }
  return out;
}

void RunVecRepSuite(Vmosaic_vec_rep* dut, mosaic::ClockDriver* clk, mosaic::Reporter* rep,
                    uint64_t seed) {
  Reset(dut, clk);

  // 1. UNIFORM + UNIFORM -> UNIFORM across all 6 ops & all 4 SEWs
  for (uint8_t vsew = 0; vsew < 4; ++vsew) {
    const uint64_t smask = SewMask(vsew);
    for (uint8_t op = 0; op <= kVopMulScalar; ++op) {
      VecCase c{};
      c.op      = op;
      c.vsew    = vsew;
      c.vl      = 16;
      c.vstart  = 0;
      c.vta     = true;
      c.vma     = true;
      c.scalar  = 0x05ULL;
      c.old_dst = MakeOldDst(0xAAAAULL);
      for (int i = 0; i < kMaxElems; ++i) {
        c.vs2[i] = (0xA5ULL + (vsew * 0x1111ULL)) & smask;
        c.vs1[i] = (0x3CULL + (vsew * 0x2222ULL)) & smask;
      }
      RunAndVerify(dut, clk, rep, c, "uniform_closed", 1, kReprUniform, kReprUniform);
    }
  }

  // 2. AFFINE + UNIFORM -> AFFINE and AFFINE + AFFINE -> AFFINE (with SEW wraparound!)
  {
    // SEW=8 wraparound: vs2 = [250, 254, 2, 6, ...], vs1 = uniform 10 -> base=(250+10)&0xFF = 4
    VecCase c{};
    c.op      = kVopAdd;
    c.vsew    = 0;  // SEW=8
    c.vl      = 16;
    c.vta     = true;
    c.vma     = true;
    c.old_dst = MakeOldDst(0xBBBBULL);
    for (int i = 0; i < kMaxElems; ++i) {
      c.vs2[i] = (250ULL + static_cast<uint64_t>(i) * 4ULL) & 0xFFULL;
      c.vs1[i] = 10ULL;
    }
    RunAndVerify(dut, clk, rep, c, "sew8_affine_wrap_input", 1, kReprAffine, kReprAffine);
    rep->Check(dut->dst_base_o == 4ULL && dut->dst_stride_o == 4ULL,
               "sew8_affine_wrap_input: base=4, stride=4");

    // Non-wrapping input SEW=8: vs2 = [10, 20, ...], vs1 = uniform 250 -> wraps at dst_base!
    for (int i = 0; i < kMaxElems; ++i) {
      c.vs2[i] = (10ULL + static_cast<uint64_t>(i) * 10ULL) & 0xFFULL;
      c.vs1[i] = 250ULL;
    }
    RunAndVerify(dut, clk, rep, c, "sew8_affine_wrap_add", 1, kReprAffine, kReprAffine);

    // SEW=16 VMUL_SCALAR wraparound
    c.op     = kVopMulScalar;
    c.vsew   = 1;
    c.scalar = 3ULL;
    for (int i = 0; i < kMaxElems; ++i) {
      c.vs2[i] = (0xFFF0ULL + static_cast<uint64_t>(i) * 0x0020ULL) & 0xFFFFULL;
    }
    RunAndVerify(dut, clk, rep, c, "sew16_mul_scalar_wrap", 1, kReprAffine, kReprAffine);

    // SEW=32 AFFINE - AFFINE cancelling stride -> UNIFORM
    c.op   = kVopSub;
    c.vsew = 2;
    for (int i = 0; i < kMaxElems; ++i) {
      c.vs2[i] = (0xFFFFFF00ULL + static_cast<uint64_t>(i) * 0x100ULL) & 0xFFFFFFFFULL;
      c.vs1[i] = (0x00000020ULL + static_cast<uint64_t>(i) * 0x100ULL) & 0xFFFFFFFFULL;
    }
    RunAndVerify(dut, clk, rep, c, "sew32_affine_cancel_to_uniform", 1, kReprUniform, kReprAffine);

    // SEW=64 AFFINE + AFFINE wraparound
    c.op   = kVopAdd;
    c.vsew = 3;
    for (int i = 0; i < kMaxElems; ++i) {
      c.vs2[i] = 0xFFFFFFFFFFFFFFF0ULL + static_cast<uint64_t>(i) * 8ULL;
      c.vs1[i] = 0x0000000000000020ULL + static_cast<uint64_t>(i) * 4ULL;
    }
    RunAndVerify(dut, clk, rep, c, "sew64_affine_wrap", 1, kReprAffine, kReprAffine);
  }

  // 3. Bitwise XOR on AFFINE + UNIFORM MUST fall back to materialization
  {
    VecCase c{};
    c.op      = kVopXor;
    c.vsew    = 2;
    c.vl      = 16;
    c.vta     = true;
    c.vma     = true;
    c.old_dst = MakeOldDst(0xCCCCULL);
    for (int i = 0; i < kMaxElems; ++i) {
      c.vs2[i] = 100ULL + static_cast<uint64_t>(i) * 3ULL;
      c.vs1[i] = 0xFFULL;
    }
    RunAndVerify(dut, clk, rep, c, "xor_affine_fallback", 0, kReprFull, kReprAffine);
  }

  // 4. Classifier MUST inspect ALL active elements (kills MOSAIC_VREP_MUTANT_SAMPLE_ONLY)
  {
    VecCase c{};
    c.op      = kVopAdd;
    c.vsew    = 2;
    c.vl      = 16;
    c.vta     = true;
    c.vma     = true;
    c.old_dst = MakeOldDst(0xDDDDULL);
    for (int i = 0; i < kMaxElems; ++i) {
      c.vs2[i] = (i == 9) ? 9999ULL : 42ULL;  // elems 0..8 identical, elem 9 breaks UNIFORM!
      c.vs1[i] = 1ULL;
    }
    RunAndVerify(dut, clk, rep, c, "late_deviation_uniform", 0, kReprFull, kReprFull);

    for (int i = 0; i < kMaxElems; ++i) {
      c.vs2[i] = (i == 11) ? 7777ULL : (10ULL + static_cast<uint64_t>(i) * 5ULL);
      c.vs1[i] = 2ULL;
    }
    RunAndVerify(dut, clk, rep, c, "late_deviation_affine", 0, kReprFull, kReprFull);

    // Sparse classification check (only 2 non-zero elems out of 16 active)
    for (int i = 0; i < kMaxElems; ++i) {
      c.vs2[i] = (i == 3) ? 100ULL : ((i == 12) ? 200ULL : 0ULL);
      c.vs1[i] = 0ULL;
    }
    RunAndVerify(dut, clk, rep, c, "sparse_classification", 0, kReprSparse, kReprSparse);
  }

  // 5. vl == 0 complete no-op
  {
    VecCase c{};
    c.op      = kVopAdd;
    c.vsew    = 3;
    c.vl      = 0;
    c.vstart  = 0;
    c.vta     = true;
    c.vma     = true;
    c.old_dst = MakeOldDst(0x12345678ULL);
    for (int i = 0; i < kMaxElems; ++i) {
      c.vs2[i] = 77ULL;
      c.vs1[i] = 88ULL;
    }
    RunAndVerify(dut, clk, rep, c, "vl_zero_noop", 0, kReprFull);
  }

  // 6. vstart > 0 prestart preservation (kills MOSAIC_VREP_MUTANT_DROP_OLD_DEST)
  {
    VecCase c{};
    c.op      = kVopAdd;
    c.vsew    = 2;
    c.vl      = 12;
    c.vstart  = 4;
    c.vta     = true;
    c.vma     = true;
    c.old_dst = MakeOldDst(0xEEEEULL);
    for (int i = 0; i < kMaxElems; ++i) {
      c.vs2[i] = 50ULL;
      c.vs1[i] = 25ULL;
    }
    RunAndVerify(dut, clk, rep, c, "vstart_prestart_preserve", 0, kReprFull);
  }

  // 7. Partial mask + mu/ma and tail + tu/ta (kills MOSAIC_VREP_MUTANT_DROP_OLD_DEST)
  {
    VecCase c{};
    c.op      = kVopAdd;
    c.vsew    = 1;
    c.vl      = 10;
    c.vstart  = 0;
    c.mask_en = true;
    c.mask    = 0x0259U;  // partial mask
    c.old_dst = MakeOldDst(0xFFFFULL);
    for (int i = 0; i < kMaxElems; ++i) {
      c.vs2[i] = 100ULL + static_cast<uint64_t>(i) * 2ULL;
      c.vs1[i] = 10ULL;
    }
    // mu + tu -> fallback preserving old_dst on both masked and tail
    c.vta = false;
    c.vma = false;
    RunAndVerify(dut, clk, rep, c, "partial_mask_mu_tu", 0, kReprFull);

    // mu + ta -> fallback preserving old_dst on masked
    c.vta = true;
    c.vma = false;
    RunAndVerify(dut, clk, rep, c, "partial_mask_mu_ta", 0, kReprFull);

    // ma + tu -> fallback preserving old_dst on tail
    c.vta = false;
    c.vma = true;
    RunAndVerify(dut, clk, rep, c, "partial_mask_ma_tu", 0, kReprFull);

    // ma + ta -> closed-form allowed!
    c.vta = true;
    c.vma = true;
    RunAndVerify(dut, clk, rep, c, "partial_mask_ma_ta_cf", 1, kReprAffine);
  }

  // 8. Saturation / widening / FP rounding flags force fallback
  for (int flag = 0; flag < 3; ++flag) {
    VecCase c{};
    c.op          = kVopAdd;
    c.vsew        = 2;
    c.vl          = 16;
    c.vta         = true;
    c.vma         = true;
    c.is_sat      = (flag == 0);
    c.is_widen    = (flag == 1);
    c.is_fp_round = (flag == 2);
    c.old_dst     = MakeOldDst(0x3333ULL);
    for (int i = 0; i < kMaxElems; ++i) {
      c.vs2[i] = 10ULL;
      c.vs1[i] = 20ULL;
    }
    RunAndVerify(dut, clk, rep, c, "sat_widen_fp_fallback", 0, kReprFull);
  }

  // 9. Partial fault + restart from new_vstart_o agrees bit-for-bit with fault-free run
  {
    VecCase full{};
    full.op      = kVopAdd;
    full.vsew    = 2;
    full.vl      = 14;
    full.vstart  = 0;
    full.vta     = false;
    full.vma     = false;
    full.mask_en = true;
    full.mask    = 0x3BD7U;
    full.old_dst = MakeOldDst(0x7777ULL);
    for (int i = 0; i < kMaxElems; ++i) {
      full.vs2[i] = 1000ULL + static_cast<uint64_t>(i) * 7ULL;
      full.vs1[i] = 55ULL;
    }
    const VecRefResult full_ref = EvalBruteForceRef(full);

    // Step 1: trap at element 6
    VecCase part1        = full;
    part1.partial_fault  = true;
    part1.fault_elem     = 6;
    RunAndVerify(dut, clk, rep, part1, "partial_fault_step1", 0, kReprFull);
    std::array<uint64_t, kMaxElems> mid_dst{};
    for (int i = 0; i < kMaxElems; ++i) {
      mid_dst[i] = ReadElem16(dut->vd_data_o, i);
    }
    const uint8_t restart_vstart = dut->new_vstart_o;
    rep->Check(restart_vstart == 6, "partial fault returns new_vstart_o == 6");

    // Step 2: restart from vstart = 6 with old_dst = mid_dst
    VecCase part2   = full;
    part2.vstart    = restart_vstart;
    part2.old_dst   = mid_dst;
    RunAndVerify(dut, clk, rep, part2, "partial_fault_restart_step2", 0, kReprFull);
    for (int i = 0; i < kMaxElems; ++i) {
      const uint64_t got = ReadElem16(dut->vd_data_o, i);
      rep->Check(got == full_ref.vd[i],
                 "partial fault restart matches single fault-free execution elem " +
                     std::to_string(i));
    }
  }

  // 10. Randomized differential campaign (200 trials across all SEWs & policies)
  mosaic::Rng rng(seed ? seed : 0x51A9BEEFULL);
  for (int t = 0; t < 200; ++t) {
    VecCase c{};
    c.op            = static_cast<uint8_t>(rng.Below(6));
    c.vsew          = static_cast<uint8_t>(rng.Below(4));
    c.vl            = static_cast<uint8_t>(rng.Below(17));
    c.vstart        = (c.vl > 0 && rng.Chance(25)) ? static_cast<uint8_t>(rng.Below(c.vl + 1)) : 0;
    c.vta           = rng.Chance(50);
    c.vma           = rng.Chance(50);
    c.mask_en       = rng.Chance(50);
    c.mask          = static_cast<uint16_t>(rng.Next() & 0xFFFFU);
    c.use_scalar    = rng.Chance(25);
    c.is_sat        = rng.Chance(10);
    c.is_widen      = rng.Chance(10);
    c.is_fp_round   = rng.Chance(10);
    c.partial_fault = rng.Chance(15);
    c.fault_elem    = static_cast<uint8_t>(rng.Below(16));
    c.scalar        = rng.Next();
    c.old_dst       = MakeOldDst(rng.Next());

    const int pat2 = static_cast<int>(rng.Below(4));
    const int pat1 = static_cast<int>(rng.Below(4));
    const uint64_t b2 = rng.Next(), s2 = rng.Next();
    const uint64_t b1 = rng.Next(), s1 = rng.Next();
    for (int i = 0; i < kMaxElems; ++i) {
      if (pat2 == 0)      c.vs2[i] = b2;
      else if (pat2 == 1) c.vs2[i] = b2 + static_cast<uint64_t>(i) * s2;
      else if (pat2 == 2) c.vs2[i] = (i == 2 || i == 11) ? b2 : 0ULL;
      else                c.vs2[i] = rng.Next();

      if (pat1 == 0)      c.vs1[i] = b1;
      else if (pat1 == 1) c.vs1[i] = b1 + static_cast<uint64_t>(i) * s1;
      else if (pat1 == 2) c.vs1[i] = (i == 5) ? b1 : 0ULL;
      else                c.vs1[i] = rng.Next();
    }
    RunAndVerify(dut, clk, rep, c, ("rand_" + std::to_string(t)).c_str());
  }
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "usage: %s --case <id> ...\n%s\n", argv[0], error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  mosaic::ClockDriver clk;
  Vmosaic_vec_rep dut;

  RunVecRepSuite(&dut, &clk, &reporter, options.seed);

  const int cycles = static_cast<int>(clk.cycle());
  if (reporter.failures() != 0) {
    return reporter.Finish("FAIL",
                           "checks=" + std::to_string(reporter.checks()) +
                               " cycles=" + std::to_string(cycles));
  }
  return reporter.Finish("PASS",
                         "checks=" + std::to_string(reporter.checks()) +
                             " cycles=" + std::to_string(cycles));
}
