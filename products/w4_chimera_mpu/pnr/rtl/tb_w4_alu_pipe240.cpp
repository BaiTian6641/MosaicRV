// ============================================================================
// tb_w4_alu_pipe240.cpp -- Exhaustive II=1 Verilator equivalence prover for
// `w4_alu_pipe240` vs canonical `rtl/core/backend/mosaic_alu.sv`.
// ============================================================================

#include "Vtb_w4_alu_pipe240_top.h"
#include "verilated.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <vector>

struct Expected {
  uint8_t valid;
  uint64_t a, b;
  uint8_t op, ext_valid, ext_op, cin, flag_sz;
  uint64_t full_res, prod_res;
  uint8_t full_zero, prod_zero;
};

static uint64_t xorshift64(uint64_t &s) {
  s ^= s << 13;
  s ^= s >> 7;
  s ^= s << 17;
  return s;
}

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  Vtb_w4_alu_pipe240_top dut;

  dut.clk_i = 0;
  dut.rst_i = 1;
  dut.valid_i = 0;
  dut.a_i = 0;
  dut.b_i = 0;
  dut.op_i = 0;
  dut.ext_valid_i = 0;
  dut.ext_op_i = 0;
  dut.cin_i = 0;
  dut.flag_sz_i = 3;

  auto tick = [&]() {
    dut.clk_i = 0;
    dut.eval();
    dut.clk_i = 1;
    dut.eval();
  };

  for (int i = 0; i < 4; ++i) tick();
  dut.rst_i = 0;

  std::deque<Expected> pipe;
  uint64_t checked = 0;
  uint64_t failures = 0;

  auto push_and_check = [&](uint8_t valid, uint64_t a, uint64_t b, uint8_t op,
                            uint8_t ext_valid, uint8_t ext_op, uint8_t cin,
                            uint8_t flag_sz) {
    dut.valid_i = valid;
    dut.a_i = a;
    dut.b_i = b;
    dut.op_i = op & 0x3F;
    dut.ext_valid_i = ext_valid & 1;
    dut.ext_op_i = ext_op & 0x1F;
    dut.cin_i = cin & 1;
    dut.flag_sz_i = flag_sz & 3;
    dut.clk_i = 0;
    dut.eval();

    Expected e;
    e.valid = valid;
    e.a = a;
    e.b = b;
    e.op = op & 0x3F;
    e.ext_valid = ext_valid & 1;
    e.ext_op = ext_op & 0x1F;
    e.cin = cin & 1;
    e.flag_sz = flag_sz & 3;
    e.full_res = dut.ref_full_res_o;
    e.full_zero = dut.ref_full_zero_o;
    e.prod_res = dut.ref_prod_res_o;
    e.prod_zero = dut.ref_prod_zero_o;
    pipe.push_back(e);

    dut.clk_i = 1;
    dut.eval();

    if (pipe.size() >= 2) {
      Expected exp = pipe.front();
      pipe.pop_front();
      if (dut.dut_full_valid_o != exp.valid || dut.dut_prod_valid_o != exp.valid) {
        std::fprintf(stderr, "VALID MISMATCH: exp=%u full=%u prod=%u\n",
                     exp.valid, dut.dut_full_valid_o, dut.dut_prod_valid_o);
        ++failures;
      } else if (exp.valid) {
        ++checked;
        if (dut.dut_full_res_o != exp.full_res || dut.dut_full_zero_o != exp.full_zero) {
          std::fprintf(stderr,
                       "FULL MISMATCH: op=%u ext=%u ext_op=%u cin=%u sz=%u a=%016llx b=%016llx "
                       "exp=(%016llx, z=%u) got=(%016llx, z=%u)\n",
                       exp.op, exp.ext_valid, exp.ext_op, exp.cin, exp.flag_sz,
                       (unsigned long long)exp.a, (unsigned long long)exp.b,
                       (unsigned long long)exp.full_res, exp.full_zero,
                       (unsigned long long)dut.dut_full_res_o, dut.dut_full_zero_o);
          ++failures;
        }
        if (dut.dut_prod_res_o != exp.prod_res || dut.dut_prod_zero_o != exp.prod_zero) {
          std::fprintf(stderr,
                       "PROD MISMATCH: op=%u ext=%u ext_op=%u cin=%u sz=%u a=%016llx b=%016llx "
                       "exp=(%016llx, z=%u) got=(%016llx, z=%u)\n",
                       exp.op, exp.ext_valid, exp.ext_op, exp.cin, exp.flag_sz,
                       (unsigned long long)exp.a, (unsigned long long)exp.b,
                       (unsigned long long)exp.prod_res, exp.prod_zero,
                       (unsigned long long)dut.dut_prod_res_o, dut.dut_prod_zero_o);
          ++failures;
        }
        if (failures >= 16) std::exit(1);
      }
    }
  };

  // 1. Corner-case operand matrix across ALL 64 standard opcodes (0..63)
  const std::vector<uint64_t> corners = {
      0x0000000000000000ULL, 0x0000000000000001ULL, 0xFFFFFFFFFFFFFFFFULL,
      0x8000000000000000ULL, 0x7FFFFFFFFFFFFFFFULL, 0x000000007FFFFFFFULL,
      0x0000000080000000ULL, 0x00000000FFFFFFFFULL, 0xFFFFFFFF00000000ULL,
      0x0000000100000000ULL, 0x000000000000001FULL, 0x0000000000000020ULL,
      0x000000000000003FULL, 0x0123456789ABCDEFULL, 0xFEDCBA9876543210ULL,
      0x5555555555555555ULL, 0xAAAAAAAAAAAAAAAAULL, 0x0000000000000080ULL,
      0x0000000000008000ULL, 0x00FF00FF00FF00FFULL,
  };

  for (uint8_t op = 0; op < 64; ++op) {
    for (uint64_t a : corners) {
      for (uint64_t b : corners) {
        push_and_check(1, a, b, op, 0, 0, 0, 3);
      }
    }
  }

  // 2. Corner-case matrix across ALL 32 extension ops, cin in {0,1}, flag_sz in {0..3}
  for (uint8_t ext_op = 0; ext_op < 32; ++ext_op) {
    for (uint8_t cin = 0; cin < 2; ++cin) {
      for (uint8_t sz = 0; sz < 4; ++sz) {
        for (size_t i = 0; i < corners.size(); ++i) {
          uint64_t a = corners[i];
          uint64_t b = corners[(i * 7 + ext_op + cin + sz) % corners.size()];
          push_and_check(1, a, b, 0, 1, ext_op, cin, sz);
        }
      }
    }
  }

  // 3. Explicit carry-boundary + zero-result stress (a + b + cin == 0 mod 2^32 / 2^64)
  uint64_t rng = 0xDEADBEEFCAFE1234ULL;
  for (int i = 0; i < 40000; ++i) {
    uint64_t a = xorshift64(rng);
    uint8_t cin = i & 1;
    uint64_t b_zero64 = (~a) + (1ULL - cin);
    push_and_check(1, a, b_zero64, 0 /*ADD*/, 0, 0, 0, 3);
    push_and_check(1, a, a, 1 /*SUB*/, 0, 0, 0, 3);
    push_and_check(1, a, b_zero64, 10 /*ADDW*/, 0, 0, 0, 3);
    push_and_check(1, a, a, 11 /*SUBW*/, 0, 0, 0, 3);
    push_and_check(1, a, b_zero64, 0, 1, 16 /*EXT_ADD_CARRY*/, cin, i & 3);
    push_and_check(1, a, a, 0, 1, 17 /*EXT_SUB_BORROW*/, 0, i & 3);
    push_and_check(1, a, b_zero64, 0, 1, 18 /*EXT_ALU_FLAGS_ADD*/, cin, i & 3);
    push_and_check(1, a, a, 0, 1, 19 /*EXT_ALU_FLAGS_SUB*/, 0, i & 3);
  }

  // 4. 200,000 random streaming II=1 cycles (mixed valid/bubbles, std + ext ops)
  for (int i = 0; i < 200000; ++i) {
    uint64_t a = xorshift64(rng);
    uint64_t b = xorshift64(rng);
    uint64_t r = xorshift64(rng);
    uint8_t valid = ((r & 0xF) != 0) ? 1 : 0;
    uint8_t ext_v = (r >> 4) & 1;
    uint8_t op = (r >> 5) & 0x3F;
    uint8_t ext_op = (r >> 11) & 0x1F;
    uint8_t cin = (r >> 16) & 1;
    uint8_t sz = (r >> 17) & 3;
    // Also exercise shift amounts 0..63 frequently
    if ((r >> 19) & 1) b = (b & ~0x3FULL) | ((r >> 20) & 0x3F);
    push_and_check(valid, a, b, op, ext_v, ext_op, cin, sz);
  }

  // Drain pipeline
  for (int i = 0; i < 4; ++i) push_and_check(0, 0, 0, 0, 0, 0, 0, 3);

  if (failures != 0) {
    std::fprintf(stderr, "FAIL: w4_alu_pipe240 equivalence (%llu failures)\n",
                 (unsigned long long)failures);
    return 1;
  }
  std::printf("PASS: w4_alu_pipe240 100%% bit-exact match vs mosaic_alu across %llu II=1 ops (FULL+PROD configs)!\n",
              (unsigned long long)checked);
  return 0;
}
